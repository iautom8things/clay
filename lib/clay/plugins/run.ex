defmodule Clay.Plugins.Run do
  @moduledoc """
  One plugin run, step by step (docs/PLUGINS.md 4.2): check the arguments,
  render, copy the inputs into a run folder, run the plugin, pass its outputs
  through the gate, place them in one scene change between two history
  checkpoints, render, record the baseline, draw the preview, write
  `run.json` and the chat card. A rerun swaps a plugin's outputs after its
  source changed; a revert takes a plugin's change back out (4.6).

  `execute/3` runs in the process the run belongs to (a `Clay.Jobs` task, see
  `Clay.Plugins.run/3`): it registers the project in `Clay.Plugins.Running`,
  so a project has one run at a time and `Clay.Plugins.cancel/1` finds it.
  """

  require Logger

  alias Clay.{Assembly, Authz, Chat, CutConnections, CutPlan, History, Project, Projects}
  alias Clay.{Scene, Settings}
  alias Clay.Accounts.Scope
  alias Clay.Plugins.{Check, Inputs, Place, Runner, Runs, Schema, Stale, Text}
  alias Clay.Mechanics.Spec
  alias Clay.Scene.{Math, Object}

  @running Clay.Plugins.Running
  @test_support Code.ensure_loaded?(Mix) and Mix.env() == :test
  @cancelled {__MODULE__, :cancelled}
  @preview_size 1000
  @cut_capture_required ~w(request canonical_scene instantiated_world parent_anchor_motion participant_geometry contacts_relations_service source_bytes render_bytes source_render_correspondence setup settings_generation request_generation profile exterior_patches code_dependencies runtime_dependencies coherent_snapshot)
  @cut_asset_bytes 1_073_741_824
  @cut_metadata_bytes 16_777_216

  @typedoc "What `plan/2` worked out: the plugin, its checked arguments and how to place it."
  @type plan :: map()

  ## Planning: everything that can fail before anything runs

  @doc """
  Checks `plugin_run`'s arguments against the scene and the manifest. Returns
  `{:ok, plan}` or `{:error, message}` with every problem at once.
  """
  @spec plan(Project.t(), map()) :: {:ok, plan()} | {:error, String.t()}
  def plan(project, args) do
    args = Map.new(args || %{}, fn {k, v} -> {to_string(k), v} end)

    with {:ok, scene} <- Scene.read(project) do
      cond do
        is_binary(args["revert"]) ->
          revert_plan(project, scene, args["revert"])

        is_binary(args["rerun"]) ->
          rerun_plan(project, scene, args)

        is_map(args["candidate"]) ->
          apply_plan(project, args)

        is_binary(args["plugin"]) ->
          fresh_plan(project, scene, args)

        true ->
          {:error,
           ~s{plugin_run needs "plugin" (find one with plugins_search), or "rerun" or "revert" with an object id.}}
      end
    end
  end

  defp plugin(id) do
    catalog = Clay.Plugins.Registry.catalog()

    case catalog.plugins[id] do
      %{"kind" => "library"} ->
        {:error, "#{id} is a library: include it in your .scad. plugin_describe shows how."}

      %{} = m ->
        {:ok, m}

      nil ->
        if Clay.Hosted.enabled?() do
          {:error, Clay.Hosted.message()}
        else
          case Enum.find(catalog.broken, fn {dir, _} -> Path.basename(dir) == id end) do
            {_dir, errors} ->
              {:error, "#{id} is broken, so it can't run: #{Enum.join(errors, "; ")}"}

            nil ->
              {:error, "There is no plugin #{id}. plugins_search finds one for a job."}
          end
        end
    end
  end

  defp fresh_plan(project, scene, args) do
    with {:ok, m} <- plugin(args["plugin"]) do
      mode = args["place"] || "derive"
      plan? = args["plan"] == true

      errors =
        Inputs.errors(m, args["inputs"], scene, project) ++
          case Schema.cast(m["params"], args["params"], "params", Settings.printers(project)) do
            {:ok, _} -> []
            {:error, errors} -> errors
          end ++
          Enum.reject(
            [
              if(mode not in ~w(derive new), do: ~s(place must be "derive" or "new")),
              if(mode == "new" and m["kind"] != "transform",
                do: ~s(place "new" is only for transforms)
              ),
              if(plan? and "plan" not in m["capabilities"],
                do: "#{m["id"]} can't plan; run it without plan"
              )
            ],
            &is_nil/1
          )

      case errors do
        [] ->
          {:ok, params} =
            Schema.cast(m["params"], args["params"], "params", Settings.printers(project))

          {:ok,
           %{
             m: m,
             args: Map.take(args, ~w(plugin inputs params place plan)),
             inputs: args["inputs"] || %{},
             params: params,
             mode: if(plan?, do: "plan", else: mode),
             stl_from: %{},
             previous: nil,
             rerun_of: nil
           }}

        errors ->
          {:error,
           "#{m["id"]} can't run with these arguments:\n" <>
             Enum.map_join(errors, "\n", &"- #{&1}")}
      end
    end
  end

  # The owner's Apply of a retained cut candidate. `actor` is an in-process scope, which
  # no JSON argument can be, so neither an agent nor a plan id can apply one.
  defp apply_plan(project, args) do
    with :ok <- Clay.Hosted.local_only(),
         {:ok, m} <- plugin(args["plugin"]),
         :ok <- applicable(project, m, args) do
      candidate = Map.take(args["candidate"], ~w(id manifest_sha256))

      {:ok,
       %{
         m: m,
         mode: "apply",
         candidate: candidate,
         actor: args["actor"],
         barrier: if(@test_support, do: args["cut_barrier"]),
         args: %{"plugin" => m["id"], "candidate" => candidate},
         inputs: %{},
         params: %{},
         stl_from: %{},
         previous: nil,
         rerun_of: nil
       }}
    end
  end

  defp applicable(project, m, args) do
    cond do
      m["id"] not in ~w(curve_split split) ->
        {:error, "#{m["id"]} plans no cuts, so it has no candidate to apply."}

      not match?(
        %{"id" => id, "manifest_sha256" => sha} when is_binary(id) and is_binary(sha),
        args["candidate"]
      ) ->
        {:error, ~s(Applying a cut needs its candidate's "id" and "manifest_sha256".)}

      not match?(%Scope{}, args["actor"]) ->
        {:error, "Only the project's owner applies a cut, from the app."}

      Authz.authorize(args["actor"], :write, project) != :ok ->
        {:error, "This project isn't yours to change."}

      true ->
        :ok
    end
  end

  defp rerun_plan(project, scene, args) do
    case made_by(project, scene, args["rerun"]) do
      {:added, run} -> regenerate_plan(project, run, args)
      {:derived, _o} -> rederive_plan(project, scene, args)
      {:error, msg} -> {:error, msg}
    end
  end

  # An object a generate run added: run it again with the new params; Place swaps
  # every output of the old run, keeping where each one was put.
  defp regenerate_plan(project, run, args) do
    with {:ok, m} <- plugin(run["plugin"]) do
      inputs = get_in(run, ["args", "inputs"]) || %{}
      params = Map.merge(get_in(run, ["args", "params"]) || %{}, args["params"] || %{})

      case Schema.cast(m["params"], params, "params", Settings.printers(project)) do
        {:ok, cast} ->
          {:ok,
           %{
             m: m,
             args: %{
               "plugin" => m["id"],
               "inputs" => inputs,
               "params" => params,
               "rerun" => args["rerun"]
             },
             inputs: inputs,
             params: cast,
             mode: "derive",
             stl_from: %{},
             previous: run["placed"],
             rerun_of: run["id"],
             rerun: args["rerun"]
           }}

        {:error, errors} ->
          {:error,
           "#{m["id"]} can't rerun with these params:\n" <>
             Enum.map_join(errors, "\n", &"- #{&1}")}
      end
    end
  end

  defp made_by(project, scene, id) do
    case Scene.get(scene, id) do
      %Object{derived: %{}} = o ->
        {:derived, o}

      %Object{} ->
        generated =
          Enum.find(Runs.list(project), fn run ->
            run["kind"] == "generate" and run["status"] == "ok" and
              id in (get_in(run, ["placed", "added"]) || [])
          end)

        if generated,
          do: {:added, generated},
          else: {:error, "No plugin made #{id}, so there is nothing to rerun or revert."}

      nil ->
        {:error, "There is no object #{id}."}
    end
  end

  defp rederive_plan(project, scene, args) do
    id = args["rerun"]

    with {:ok, o} <- derived_object(scene, id),
         {:ok, m} <- plugin(o.derived["plugin"]),
         %{} = old <-
           Runs.get(project, o.derived["run"]) ||
             {:error,
              "#{id}'s run #{o.derived["run"]} is gone, so it can't rerun; run #{o.derived["plugin"]} on #{id} again instead."},
         false <-
           old["mode"] == "apply" &&
             {:error, "A cut reruns as a new cut: plan it again and apply the new candidate."} do
      given = get_in(old, ["args", "params"]) || %{}
      params = Map.merge(given, args["params"] || %{})
      # Inputs other than the object itself (a texture's photo) can change on a rerun.
      inputs =
        (old["args"]["inputs"] || %{})
        |> retarget(get_in(old, ["placed", "object"]), id)
        |> Map.merge(Map.reject(args["inputs"] || %{}, fn {_slot, v} -> v == id end))

      case Schema.cast(m["params"], params, "params", Settings.printers(project)) do
        {:ok, cast} ->
          {:ok,
           %{
             m: m,
             args: %{
               "plugin" => m["id"],
               "inputs" => inputs,
               "params" => params,
               "rerun" => id
             },
             inputs: inputs,
             params: cast,
             mode: "derive",
             stl_from: %{id => o.derived["from"]},
             previous: old["placed"],
             rerun_of: old["id"],
             rerun: id
           }}

        {:error, errors} ->
          {:error,
           "#{m["id"]} can't rerun with these params:\n" <>
             Enum.map_join(errors, "\n", &"- #{&1}")}
      end
    end
  end

  # What a run derived may since have become the source of a later run (texture,
  # then emboss moves the textured mesh to knob_src2): the rerun works on that object.
  defp retarget(inputs, from, id) when is_map(inputs) and is_binary(from) and from != id,
    do: Map.new(inputs, fn {slot, v} -> {slot, if(v == from, do: id, else: v)} end)

  defp retarget(inputs, _from, _id), do: inputs

  defp revert_plan(project, scene, id) do
    with {:added, run} <- made_by(project, scene, id) do
      {:error,
       "#{run["plugin"]} added #{id}, so there is nothing of it to take back: remove_object " <>
         "removes it, or restore ##{run["before"]} undoes that whole run."}
    else
      _ -> derived_revert_plan(scene, id)
    end
  end

  defp derived_revert_plan(scene, id) do
    with {:ok, o} <- derived_object(scene, id) do
      {:ok,
       %{
         revert: id,
         plugin: o.derived["plugin"],
         run: o.derived["run"],
         m: Clay.Plugins.Registry.catalog().plugins[o.derived["plugin"]]
       }}
    end
  end

  defp derived_object(scene, id) do
    case Scene.get(scene, id) do
      nil -> {:error, "There is no object #{id}."}
      %Object{derived: %{}} = o -> {:ok, o}
      %Object{} -> {:error, "No plugin made #{id}, so there is nothing to rerun or revert."}
    end
  end

  ## Running

  @doc """
  Carries out `plan`. Options: `source` (`:agent` | `:user`), `on_progress`
  (`fun.(stage, fraction)`). Returns `{:ok, run}` (run.json plus `"preview"`
  and `"images"`, absolute paths) or `{:error, message}`.
  """
  @spec execute(Project.t(), plan(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def execute(project, plan, opts) do
    with :ok <- register(project, plan) do
      # One run at a time, so no Apply is halfway through its commit now.
      recover(project)

      case plan do
        %{revert: id} -> revert(project, id, plan, opts)
        %{rerun: id} -> rerun(project, id, plan, opts)
        %{mode: "apply"} -> apply_cut(project, plan, opts)
        _ -> perform(project, plan, opts)
      end
    end
  end

  defp register(project, plan) do
    title = (plan[:m] && plan.m["title"]) || plan[:plugin]

    info = %{
      title: title,
      object: plan[:revert] || plan[:rerun] || first_object(plan),
      candidate: plan[:candidate],
      at: System.monotonic_time(:second)
    }

    candidate = plan[:candidate]

    case Registry.register(@running, Project.key(project), info) do
      {:ok, _} ->
        :ok

      {:error, {:already_registered, _pid}} ->
        case Registry.lookup(@running, Project.key(project)) do
          # A second Apply of the same candidate waits for the first, then finds its commit.
          [{pid, %{candidate: ^candidate}}] when is_map(candidate) ->
            ref = Process.monitor(pid)

            receive do
              {:DOWN, ^ref, :process, _pid, _reason} -> register(project, plan)
            after
              to_timeout(second: plan.m["runtime"]["timeout_s"]) ->
                Process.demonitor(ref, [:flush])
                {:error, "#{title} is still applying this cut."}
            end

          [{_pid, other}] ->
            on = if other.object, do: " on #{other.object}", else: ""
            ago = System.monotonic_time(:second) - other.at
            {:error, "#{other.title} is still running#{on}, started #{ago} s ago."}

          [] ->
            register(project, plan)
        end
    end
  end

  defp first_object(%{m: m, inputs: inputs}) do
    Enum.find_value(m["inputs"] || [], fn
      %{"type" => "object", "name" => n} -> inputs[n]
      %{"type" => "objects", "name" => n} -> List.first(inputs[n] || [])
      _ -> nil
    end)
  end

  defp first_object(_plan), do: nil

  # A chain reruns from the bottom up: a stale source that a plugin made is
  # rerun first.
  defp rerun(project, id, plan, opts) do
    scene = Scene.load(project)
    from = Scene.get(scene, plan.stl_from[id])

    pre =
      if from && from.derived && Map.has_key?(Stale.stale(project, scene), from.id) do
        with {:ok, inner} <- plan(project, %{"rerun" => from.id}) do
          case rerun(project, from.id, inner, opts) do
            {:ok, _} -> :ok
            error -> error
          end
        end
      else
        :ok
      end

    with :ok <- pre, do: perform(project, plan, opts)
  end

  defp perform(project, plan, opts) do
    %{m: m} = plan
    started = DateTime.utc_now()
    deadline = System.monotonic_time(:millisecond) + m["runtime"]["timeout_s"] * 1000
    progress = progress_fun(m, opts)
    progress.("Rendering the scene", 0.0)

    with :ok <- Runs.prune(project),
         {:ok, scene, anchors, failed} <- render_inputs(project, plan) do
      run_id = Runs.create(project, m["id"])
      run_dir = Runs.dir(project, run_id)
      base = base_record(plan, run_id, started, opts)
      attempt = if cut_plan?(plan), do: cut_attempt(project), else: nil
      capture_opts = if attempt, do: [attempt: attempt, deadline: deadline], else: []

      try do
        case prepare(project, plan, scene, anchors, run_id, failed, capture_opts) do
          {:ok, request, record} ->
            File.write!(
              Path.join(run_dir, "request.json"),
              Jason.encode_to_iodata!(request, pretty: true)
            )

            base = Map.merge(base, %{"inputs" => record, "params" => request["params"]})
            go(project, plan, request, base, scene, anchors, progress, opts)

          {:error, msg} ->
            finish_failed(project, base, "error", msg, plan)
        end
      after
        if attempt, do: File.rm_rf(attempt)
      end
    end
  end

  defp render_inputs(project, plan) do
    needed = plan.inputs |> Map.values() |> List.flatten() |> Enum.map(&(plan.stl_from[&1] || &1))

    {failed, anchors} =
      case Assembly.render(project, views: false, announce: false) do
        {:ok, result} ->
          {%{}, if(cut_plan?(plan), do: result.anchors, else: Scene.cached_anchors(project))}

        {:error, failed} ->
          {failed, Scene.cached_anchors(project)}
      end

    case for(id <- needed, Map.has_key?(failed, id), do: id) do
      [] ->
        {:ok, Scene.load(project), anchors, failed}

      ids ->
        {:error,
         "#{Enum.join(ids, ", ")} didn't render, so #{plan.m["id"]} can't run on it: " <>
           Enum.map_join(ids, "\n", &failed[&1])}
    end
  end

  defp prepare(project, plan, scene, anchors, run_id, failed, opts) do
    %{m: m} = plan
    root = opts[:attempt] || Runs.dir(project, run_id)

    input_opts =
      if opts[:attempt], do: [in_dir: Path.join(root, "in"), deadline: opts[:deadline]], else: []

    with :ok <- cut_budget(opts[:deadline]),
         {:ok, req_inputs, record} <-
           Inputs.build(
             project,
             m,
             plan.inputs,
             scene,
             anchors,
             run_id,
             plan.stl_from,
             Keyword.put(input_opts, :failed, failed)
           ),
         {:ok, params} <-
           Inputs.resolve_regions(
             project,
             m,
             plan.params,
             req_inputs,
             scene,
             anchors,
             run_id,
             input_opts
           ),
         {:ok, req_inputs} <-
           Inputs.resolve_saved_regions(
             project,
             m,
             params,
             req_inputs,
             scene,
             anchors,
             run_id,
             input_opts
           ) do
      printer_id = printer_param(m, params)
      printer = Settings.printer(project, printer_id) || Settings.printer(project, nil)
      printer = Map.merge(printer, opts[:printer] || %{})
      material = Enum.find_value(Map.values(req_inputs), &material/1)

      request = %{
        "api_version" => 1,
        "plugin" => %{"id" => m["id"], "version" => m["version"], "dir" => m["dir"]},
        "run_id" => run_id,
        "mode" => if(plan.mode == "plan", do: "plan", else: "run"),
        "project" => %{"dir" => project.dir, "slug" => project.slug, "title" => project.title},
        "inputs" => req_inputs,
        "params" => params,
        "out_dir" => Path.join(root, "out"),
        "work_dir" => Path.join(root, "work"),
        "context" => %{
          "printer" => Map.take(printer, ~w(id title bed usable)),
          "printers" =>
            Map.new(Settings.printers(project), fn {id, p} ->
              {id, Map.take(p, ~w(id title bed usable))}
            end),
          "fit" => opts[:fit] || Settings.fit(project, printer["id"], material),
          "catalog" => Application.app_dir(:clay, "priv/hardware/index.json"),
          "openscad" => System.find_executable(Application.fetch_env!(:clay, :openscad)),
          "openscadpath" => System.get_env("OPENSCADPATH") || "",
          "clay_py" => Application.fetch_env!(:clay, :py_project)
        },
        "limits" => %{
          "timeout_s" => m["runtime"]["timeout_s"],
          "max_triangles" => m["limits"]["max_triangles"]
        }
      }

      request =
        if m["id"] in ~w(curve_split split) and
             (cut_plan?(plan) or params["joint"] in ~w(snap press)) do
          binding =
            cut_context(project, plan, scene, anchors, request, printer, failed, opts[:deadline])

          put_in(request, ["context", "cut_connectors"], binding)
        else
          request
        end

      request =
        if opts[:attempt] do
          envelope = cut_capture(project, plan, scene, anchors, failed, request, opts)
          put_in(request, ["context", "cut_candidate"], envelope)
        else
          request
        end

      {:ok, request, record}
    end
  end

  # These are owned run inputs, never paths into the live render cache. Missing
  # participants remain in the exact spec so they cannot imply a clear world.
  defp cut_context(project, plan, scene, anchors, request, printer, failed, deadline) do
    input = first_input(request)
    dir = Path.join([Path.dirname(request["out_dir"]), "in", "cut-context"])
    File.mkdir_p!(dir)
    spec = Spec.build(project, scene, anchors, [exact: true], %{})

    objects = Map.new(scene.objects, &{&1.id, &1})

    bodies =
      spec["bodies"]
      |> Enum.with_index()
      |> Enum.map(fn {body, index} ->
        id = body["id"]
        from = if id == input["id"], do: input["stl"], else: body["stl"]
        to = Path.join(dir, "body-#{index}.stl")
        rendered_from = if id == input["id"], do: plan.stl_from[id] || id, else: id

        captured =
          cond do
            Map.has_key?(failed, rendered_from) ->
              %{
                "status" => "render_failed",
                "error" => failed[rendered_from],
                "stl" => nil,
                "sha256" => nil
              }

            not File.regular?(from) ->
              %{
                "status" => "missing",
                "error" => "No rendered geometry",
                "stl" => nil,
                "sha256" => nil
              }

            true ->
              result =
                with {:ok, from} <- cut_source_path(project, from),
                     do: copy_cut_stream(from, to, deadline)

              case result do
                {:ok, hash} ->
                  %{"status" => "captured", "stl" => to, "sha256" => hash}

                {:error, reason} ->
                  %{
                    "status" => "copy_failed",
                    "error" => inspect(reason),
                    "stl" => nil,
                    "sha256" => nil
                  }
              end
          end

        body
        |> Map.merge(captured)
        |> Map.put("object", Object.to_map(objects[id]))
        |> Map.put("rendered_from", rendered_from)
      end)

    issues = for b <- bodies, b["status"] != "captured", do: Map.take(b, ~w(id status error))

    snapshot = %{
      "schema_version" => 1,
      "run_id" => request["run_id"],
      "plugin_id" => plan.m["id"],
      "params" => request["params"],
      "scene" => Map.put(Scene.to_map(scene), "joints", scene.joints),
      "anchors" => anchors,
      "source" => %{
        "id" => input["id"],
        "rendered_from" => plan.stl_from[input["id"]] || input["id"],
        "stl" => input["stl"],
        "sha256" => input["sha256"],
        "input" => input,
        "matrix" => Scene.world_matrix(scene, input["id"], anchors, 0.0),
        "input_matrix" => input["matrix"],
        "copies" => Scene.instance_matrices(scene, input["id"], anchors, 0.0)
      },
      "setup" => %{"printer" => printer, "fit" => request["context"]["fit"]},
      "mechanics" => Map.put(spec, "bodies", bodies),
      "issues" => issues,
      "geometry_captured" => issues == [],
      "complete" => false
    }

    path = Path.join(dir, "context.json")
    body = Jason.encode!(snapshot, pretty: true)

    if byte_size(body) > @cut_metadata_bytes,
      do: raise(ArgumentError, "cut context exceeds metadata bounds")

    {:ok, hash} = write_cut_bytes(path, body, deadline)
    %{"path" => path, "sha256" => hash}
  end

  @doc "Creates one owned cut capture attempt outside the run and overlay pruners."
  def cut_attempt(project) do
    name = Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
    destination = Project.path(project, "cut_candidates/attempts/#{name}")
    {:ok, destination} = Projects.safe_path(project, destination)
    for child <- ~w(in out work), do: File.mkdir_p!(Path.join(destination, child))
    destination
  end

  @doc "Captures a registered cut plan inside its caller's owned job, without placement."
  def capture_cut(project, plan, opts \\ []) do
    if cut_plan?(plan) do
      attempt = opts[:attempt] || cut_attempt(project)
      run_id = opts[:run_id] || "cut-#{Path.basename(attempt)}"
      timeout = opts[:timeout] || to_timeout(second: plan.m["runtime"]["timeout_s"])

      opts =
        Keyword.merge(
          [attempt: attempt, deadline: System.monotonic_time(:millisecond) + timeout],
          opts
        )

      try do
        result =
          with :ok <- cut_budget(opts[:deadline]),
               {:ok, scene, anchors, failed} <- render_inputs(project, plan),
               :ok <- cut_budget(opts[:deadline]),
               {:ok, request, record} <-
                 prepare(project, plan, scene, anchors, run_id, failed, opts) do
            {:ok,
             %{
               request: request,
               record: record,
               scene: scene,
               anchors: anchors,
               failed: failed,
               attempt: attempt
             }}
          end

        case result do
          {:ok, _} ->
            result

          error ->
            File.rm_rf(attempt)
            error
        end
      rescue
        error ->
          File.rm_rf(attempt)
          reraise error, __STACKTRACE__
      catch
        kind, reason ->
          File.rm_rf(attempt)
          :erlang.raise(kind, reason, __STACKTRACE__)
      end
    else
      {:error, "Cut capture requires a registered curve_split or split planning request."}
    end
  end

  defp cut_plan?(plan), do: plan.mode == "plan" and plan.m["id"] in ~w(curve_split split)

  defp cut_capture(project, plan, scene, anchors, failed, request, opts) do
    attempt = %{dir: opts[:attempt], deadline: opts[:deadline]}
    context_path = request["context"]["cut_connectors"]["path"]
    {:ok, context_body} = read_cut_metadata(context_path, attempt.deadline)
    context = Jason.decode!(context_body)

    scene_asset =
      retain_cut_bytes(
        attempt,
        "scene.json",
        Scene.canonical(scene),
        "canonical-scene"
      )

    anchors_asset = retain_cut_bytes(attempt, "anchors.json", Jason.encode!(anchors), "anchors")

    context_asset =
      cut_asset(
        context_path,
        "host/context.json",
        "exact-context",
        request["context"]["cut_connectors"]["sha256"]
      )

    {objects, object_assets} = capture_cut_objects(project, scene, anchors, request, attempt)

    objects_asset =
      retain_cut_bytes(attempt, "objects.json", Jason.encode!(objects), "observed-objects")

    {dependencies, code_assets} = capture_cut_code(attempt)

    catalog =
      capture_cut_file(
        project,
        attempt,
        request["context"]["catalog"],
        "catalog",
        "hardware-catalog"
      )

    generated =
      capture_cut_file(
        project,
        attempt,
        Clay.ScadLib.path(project),
        "clay-library",
        "generated-library"
      )

    setup = Map.drop(request["context"], ~w(cut_connectors cut_candidate))
    setup_asset = retain_cut_bytes(attempt, "setup.json", Jason.encode!(setup), "effective-setup")
    input_assets = capture_input_files(attempt)

    assets =
      [scene_asset, anchors_asset, context_asset, objects_asset, setup_asset] ++
        object_assets ++
        code_assets ++
        input_assets ++ Enum.flat_map([catalog, generated], &List.wrap(&1["asset"]))

    assets = Enum.uniq_by(assets, & &1["file"])
    unknown = fn reason -> %{"status" => "unavailable", "reason" => reason} end

    items =
      Map.new(
        @cut_capture_required,
        &{&1, unknown.("required evidence is not supplied by this capture authority")}
      )

    items =
      Map.merge(items, %{
        "request" => %{
          "status" => "captured",
          "identity" => %{"submitted" => plan.args, "normalized" => request["params"]}
        },
        "canonical_scene" => %{
          "status" => "captured",
          "identity" => %{
            "sha256" => scene_asset["sha256"],
            "observation" => "scene read after render"
          }
        },
        "instantiated_world" => %{
          "status" => "captured",
          "identity" => %{
            "objects" => Enum.map(objects, &Map.take(&1, ~w(id matrix copies))),
            "anchors_sha256" => anchors_asset["sha256"],
            "anchor_origin" =>
              if(failed == %{},
                do: "render return, unrounded",
                else: "cached manifest anchors, stored precision"
              )
          }
        },
        "parent_anchor_motion" => %{
          "status" => "captured",
          "identity" => %{
            "scene_sha256" => scene_asset["sha256"],
            "anchors_sha256" => anchors_asset["sha256"]
          }
        },
        "participant_geometry" => %{
          "status" =>
            if(
              context["geometry_captured"] and
                Enum.all?(objects, &(&1["render"]["status"] == "captured")),
              do: "captured",
              else: "unavailable"
            ),
          "reason" => "per-object capture statuses remain authoritative",
          "identity" => %{"mechanics" => context["mechanics"], "all_scene_objects" => objects}
        },
        "contacts_relations_service" =>
          Map.put(
            unknown.("observed mechanics assumptions are not verified contact/service evidence"),
            "observed",
            context["mechanics"]
          ),
        "source_bytes" =>
          Map.put(
            unknown.(
              "literal local files are observed; computed imports, path libraries and full source closure are unavailable"
            ),
            "observed",
            Enum.map(objects, &Map.take(&1, ~w(id source_evidence)))
          ),
        "render_bytes" => %{
          "status" =>
            if(Enum.all?(objects, &(&1["render"]["status"] == "captured")),
              do: "captured",
              else: "unavailable"
            ),
          "reason" => "per-object render statuses remain authoritative",
          "identity" => Enum.map(objects, &Map.take(&1, ~w(id render)))
        },
        "source_render_correspondence" =>
          unknown.("Assembly cache identities provide no content-complete source/render receipt"),
        "setup" => %{
          "status" => "captured",
          "identity" => %{
            "sha256" => setup_asset["sha256"],
            "values" => setup,
            "origin" =>
              if(opts[:printer] || opts[:fit],
                do: "effective request overrides and separate Settings getters",
                else: "separate Settings getters"
              )
          }
        },
        "settings_generation" =>
          unknown.("no coherent raw settings snapshot or trusted settings generation authority"),
        "request_generation" =>
          unknown.("attempt identity is not a trusted cut/request generation"),
        "coherent_snapshot" =>
          unknown.("scene, anchors, source files, renders and settings were observed separately"),
        "code_dependencies" => %{"status" => "captured", "identity" => dependencies}
      })

    {:ok, store_root} =
      Projects.safe_path(project, Project.path(project, "cut_candidates/bundles"))

    %{
      "store_root" => store_root,
      "expires_at" => System.system_time(:second) + 86400,
      "remaining_ms" => max(0, opts[:deadline] - System.monotonic_time(:millisecond)),
      "host_deadline_ms" => opts[:deadline],
      "attempt" => Path.basename(attempt.dir),
      "submitted" => plan.args,
      "capture" => %{
        "status" => "unavailable",
        "required" => @cut_capture_required,
        "items" => items,
        "reasons" => [
          "source/render correspondence, coherent snapshot and trusted settings/request generations are unavailable"
        ]
      },
      "assets" => assets,
      "dependencies" => dependencies,
      "source_roots" => [Path.join(attempt.dir, "in")]
    }
  end

  defp capture_cut_objects(project, scene, anchors, request, attempt) do
    input = first_input(request)

    Enum.map_reduce(scene.objects, [], fn object, assets ->
      rendered =
        if object.id == input["id"], do: input["stl"], else: Assembly.stl_path(project, object.id)

      render = capture_cut_file(project, attempt, rendered, "render-#{object.id}", "scene-render")
      source = capture_cut_source(project, attempt, object)

      row = %{
        "id" => object.id,
        "object" => Object.to_map(object),
        "matrix" => Scene.world_matrix(scene, object.id, anchors, 0.0),
        "copies" => Scene.instance_matrices(scene, object.id, anchors, 0.0),
        "render" => render,
        "source_evidence" => source
      }

      {row,
       assets ++
         List.wrap(render["asset"]) ++ Enum.flat_map(source["files"], &List.wrap(&1["asset"]))}
    end)
  end

  defp capture_cut_source(project, attempt, object) do
    source = object.source || %{}
    generated = Project.path(project, "out/gen/#{object.id}.scad")

    paths =
      case source do
        %{"type" => type, "file" => file} when type in ~w(scad mesh) ->
          [Path.expand(file, project.dir)]

        %{"type" => "library", "name" => name} ->
          [generated, Path.join(Clay.Assembly.Sources.library_dir(), "#{name}.scad")]

        %{"type" => "hardware"} ->
          item = Clay.Hardware.item(source["item"])

          case get_in(item || %{}, ["render", "module"]) do
            module when is_binary(module) ->
              [generated, Application.app_dir(:clay, "priv/hardware/#{module}.scad")]

            _ ->
              [generated]
          end

        %{"type" => type} when type in ~w(primitive outline) ->
          [generated]

        _ ->
          []
      end

    files =
      Enum.flat_map(paths, fn path ->
        primary = capture_cut_file(project, attempt, path, "source-#{object.id}", "source")

        if Path.extname(path) == ".scad" and primary["status"] == "captured" do
          deps =
            if File.stat!(path).size <= @cut_metadata_bytes,
              do: scad_deps(project, attempt, object, path),
              else: [
                %{
                  "status" => "unavailable",
                  "source" => path,
                  "kind" => "unscanned",
                  "reason" => "source is too large to scan for includes and imports"
                }
              ]

          [primary | deps]
        else
          [primary]
        end
      end)

    %{
      "description" => source,
      "files" => files,
      "status" => "unavailable",
      "observed_hardware_item" =>
        if(source["type"] == "hardware", do: Clay.Hardware.item(source["item"])),
      "reasons" => [
        "complete library/computed-import/runtime closure and source/render correspondence unavailable"
      ]
    }
  end

  # Each file the source includes or uses, and each file they import, as OpenSCAD reads
  # them; what can't be resolved or hashed is recorded unavailable, with its `kind`.
  defp scad_deps(project, attempt, object, path) do
    path
    |> Clay.Assembly.Sources.deps(Clay.ScadLib.path(project))
    |> Enum.flat_map(fn {file, text} ->
      code = String.replace(text, ~r{/\*.*?\*/|//[^\n]*}s, "")

      observed =
        case safe_cut_source(project, file) do
          {:ok, _} ->
            %{
              "status" => "captured",
              "source" => file,
              "asset" =>
                retain_cut_bytes(
                  attempt,
                  "source-#{object.id}-#{cut_hash(file)}.scad",
                  text,
                  "source-dependency"
                )
            }

          :error ->
            %{
              "status" => "unavailable",
              "source" => file,
              "reason" => "source dependency is outside supported safe roots"
            }
        end

      imports =
        for {:literal, rel} <- scad_imports(code) do
          # OpenSCAD looks next to the importing file, then next to the file it renders.
          candidates = [
            Path.expand(rel, Path.dirname(file)),
            Path.expand(rel, Path.dirname(path))
          ]

          case Enum.find(candidates, &File.regular?/1) do
            nil ->
              %{
                "status" => "unavailable",
                "source" => hd(candidates),
                "reference" => rel,
                "kind" => "import",
                "reason" => "literal import resolves to no file"
              }

            found ->
              capture_cut_file(project, attempt, found, "import-#{object.id}", "literal-import")
          end
        end

      computed =
        if :computed in scad_imports(code),
          do: [
            %{
              "status" => "unavailable",
              "source" => file,
              "kind" => "computed",
              "reason" => "import or surface with a computed file name"
            }
          ],
          else: []

      includes =
        for [_, rel] <- Regex.scan(~r/^\s*(?:include|use)\s*<([^>]+)>/m, code),
            candidate = Path.expand(rel, Path.dirname(file)),
            not File.regular?(candidate),
            do: %{
              "status" => "unavailable",
              "source" => candidate,
              "reference" => rel,
              "kind" => "include",
              "reason" => "literal include/use is unresolved locally"
            }

      if file == path,
        do: Enum.uniq(imports) ++ includes ++ computed,
        else: [observed | Enum.uniq(imports) ++ includes ++ computed]
    end)
  end

  # Every import or surface call in comment-free `code`: `{:literal, path}` when its file
  # is a string, whichever argument names it, else `:computed`.
  defp scad_imports(code) do
    for [{at, _}] <- Regex.scan(~r/\b(?:import|surface)\s*\(/, code, return: :index) do
      case Regex.run(
             ~r/\G(?:import|surface)\s*\(\s*(?:[^)"]*?\bfile\s*=\s*)?"([^"]+)"/,
             code,
             offset: at,
             capture: :all_but_first
           ) do
        [rel] -> {:literal, rel}
        nil -> :computed
      end
    end
  end

  defp safe_cut_source(project, path) do
    roots = [
      project.dir,
      Clay.Assembly.Sources.library_dir(),
      Application.app_dir(:clay, "priv/hardware")
    ]

    Enum.find_value(roots, :error, fn root ->
      case Projects.safe_path(root, path) do
        {:ok, _} = found -> found
        :error -> nil
      end
    end)
  end

  defp capture_cut_file(project, attempt, source, label, role) do
    name = "#{label}-#{cut_hash(source)}#{Path.extname(source)}"
    destination = Path.join([attempt.dir, "in", "evidence", name])
    File.mkdir_p!(Path.dirname(destination))

    with {:ok, source} <- safe_cut_source(project, source),
         {:ok, hash} <- copy_cut_stream(source, destination, attempt.deadline) do
      %{
        "status" => "captured",
        "source" => source,
        "asset" => cut_asset(destination, "host/evidence/#{name}", role, hash)
      }
    else
      error -> %{"status" => "unavailable", "source" => source, "reason" => inspect(error)}
    end
  end

  defp retain_cut_bytes(attempt, name, body, role) do
    destination = Path.join([attempt.dir, "in", "evidence", name])
    File.mkdir_p!(Path.dirname(destination))
    {:ok, hash} = write_cut_bytes(destination, body, attempt.deadline)
    cut_asset(destination, "host/evidence/#{name}", role, hash)
  end

  defp cut_asset(source, file, role, hash),
    do: %{"source" => source, "file" => file, "role" => role, "sha256" => hash}

  defp cut_hash(value), do: :crypto.hash(:sha256, value) |> Base.encode16(case: :lower)

  defp cut_source_path(project, source) do
    case Projects.safe_path(project, source) do
      {:ok, source} -> {:ok, source}
      :error -> {:error, "source must stay inside the project without symlinks"}
    end
  end

  defp cut_budget(deadline) do
    if is_number(deadline) and System.monotonic_time(:millisecond) >= deadline,
      do: {:error, "cut capture exhausted its request deadline"},
      else: :ok
  end

  defp copy_cut_stream(source, destination, deadline) do
    with :ok <- cut_budget(deadline),
         {:ok, %{type: :regular, size: size}} when size <= @cut_asset_bytes <- File.stat(source),
         {:ok, input} <- :file.open(String.to_charlist(source), [:read, :binary, :raw]) do
      try do
        if destination do
          case :file.open(String.to_charlist(destination), [:write, :binary, :raw]) do
            {:ok, output} ->
              result =
                try do
                  cut_stream_loop(input, output, :crypto.hash_init(:sha256), 0, deadline)
                after
                  :file.close(output)
                end

              if match?({:error, _}, result), do: File.rm(destination)
              result

            error ->
              error
          end
        else
          cut_stream_loop(input, nil, :crypto.hash_init(:sha256), 0, deadline)
        end
      after
        :file.close(input)
      end
    else
      {:ok, _} -> {:error, "cut asset exceeds byte bounds or is not a regular file"}
      error -> error
    end
  end

  defp cut_stream_loop(input, output, hash, size, deadline) do
    with :ok <- cut_budget(deadline) do
      case :file.read(input, 1_048_576) do
        :eof ->
          {:ok, :crypto.hash_final(hash) |> Base.encode16(case: :lower)}

        {:ok, bytes} when size + byte_size(bytes) <= @cut_asset_bytes ->
          with :ok <- if(output, do: :file.write(output, bytes), else: :ok),
               do:
                 cut_stream_loop(
                   input,
                   output,
                   :crypto.hash_update(hash, bytes),
                   size + byte_size(bytes),
                   deadline
                 )

        {:ok, _} ->
          {:error, "cut asset exceeds byte bounds"}

        error ->
          error
      end
    end
  end

  defp write_cut_bytes(destination, bytes, deadline) when byte_size(bytes) <= @cut_asset_bytes do
    with :ok <- cut_budget(deadline),
         {:ok, output} <- :file.open(String.to_charlist(destination), [:write, :binary, :raw]) do
      try do
        write_cut_chunks(output, bytes, :crypto.hash_init(:sha256), deadline)
      after
        :file.close(output)
      end
    end
  end

  defp write_cut_bytes(_destination, _bytes, _deadline),
    do: {:error, "cut asset exceeds byte bounds"}

  defp write_cut_chunks(_output, <<>>, hash, deadline) do
    with :ok <- cut_budget(deadline),
         do: {:ok, :crypto.hash_final(hash) |> Base.encode16(case: :lower)}
  end

  defp write_cut_chunks(output, bytes, hash, deadline) do
    count = min(byte_size(bytes), 1_048_576)
    <<chunk::binary-size(count), rest::binary>> = bytes

    with :ok <- cut_budget(deadline),
         :ok <- :file.write(output, chunk),
         do: write_cut_chunks(output, rest, :crypto.hash_update(hash, chunk), deadline)
  end

  defp read_cut_metadata(source, deadline) do
    with :ok <- cut_budget(deadline),
         {:ok, input} <- :file.open(String.to_charlist(source), [:read, :binary, :raw]) do
      try do
        read_cut_chunks(input, [], 0, deadline)
      after
        :file.close(input)
      end
    end
  end

  defp read_cut_chunks(input, chunks, size, deadline) do
    with :ok <- cut_budget(deadline) do
      case :file.read(input, 1_048_576) do
        :eof ->
          {:ok, chunks |> Enum.reverse() |> IO.iodata_to_binary()}

        {:ok, bytes} when size + byte_size(bytes) <= @cut_metadata_bytes ->
          read_cut_chunks(input, [bytes | chunks], size + byte_size(bytes), deadline)

        {:ok, _} ->
          {:error, "cut metadata exceeds byte bounds"}

        error ->
          error
      end
    end
  end

  defp capture_input_files(attempt) do
    Path.wildcard(Path.join([attempt.dir, "in", "**", "*"]), match_dot: true)
    |> Enum.filter(
      &(File.regular?(&1) and
          not String.starts_with?(&1, Path.join([attempt.dir, "in", "evidence"]) <> "/"))
    )
    |> Enum.map(fn file ->
      {:ok, file} = Projects.safe_path(attempt.dir, file)
      {:ok, hash} = copy_cut_stream(file, nil, attempt.deadline)

      cut_asset(
        file,
        "host/inputs/" <> Path.relative_to(file, Path.join(attempt.dir, "in")),
        "captured-input",
        hash
      )
    end)
  end

  defp capture_cut_code(attempt) do
    modules = [
      __MODULE__,
      Inputs,
      Clay.CurveSplit.Preview,
      Clay.Plugins.Manifest,
      Schema,
      Check,
      Runner,
      Runs,
      Spec,
      Scene,
      Object,
      Math,
      Settings,
      Clay.Hardware,
      Clay.Hardware.Holes,
      Assembly,
      Clay.Assembly.Sources,
      Clay.Assembly.Echo,
      Clay.Assembly.Stl,
      Clay.Scad,
      Clay.ScadLib,
      Clay.Plugins.Libraries
    ]

    Enum.map_reduce(modules, [], fn module, assets ->
      name = "host-code/#{module}"

      case :code.get_object_code(module) do
        {^module, bytes, _file} ->
          asset = retain_cut_bytes(attempt, "#{module}.beam", bytes, "host-code")

          {%{
             "name" => name,
             "group" => "host-code",
             "sha256" => asset["sha256"],
             "identity" => %{"kind" => "available BEAM object code"}
           }, [asset | assets]}

        :error ->
          {%{
             "name" => name,
             "group" => "host-code",
             "status" => "unavailable",
             "reason" => "BEAM code bytes unavailable"
           }, assets}
      end
    end)
  end

  defp request_timeout(request, fallback) do
    case get_in(request, ["context", "cut_candidate", "host_deadline_ms"]) do
      deadline when is_number(deadline) ->
        max(1, trunc(deadline) - System.monotonic_time(:millisecond))

      _ ->
        fallback
    end
  end

  defp transfer_cut_outputs(project, request, result, run_dir) do
    if request["context"]["cut_candidate"] do
      artifacts =
        for connection <- get_in(result, ["data", "connector_development", "connections"]) || [],
            {_name, artifact} <- connection["artifacts"] || %{},
            do: artifact

      overlays =
        if result["curve_preview"],
          do: Enum.map(~w(piece.bin caps.bin field.bin), &%{"file" => &1}),
          else: []

      descriptor = result["candidate"] || %{}

      Enum.reduce_while(result["outputs"] ++ artifacts ++ overlays, :ok, fn output, :ok ->
        retained =
          Enum.find(
            descriptor["assets"] || [],
            &(&1["file"] in [
                "outputs/" <> output["file"],
                "evidence/" <> output["file"],
                "preview/" <> output["file"]
              ])
          )

        destination = Path.join([run_dir, "out", output["file"]])

        with true <- is_map(retained),
             source = Path.join(descriptor["dir"], retained["file"]),
             {:ok, source} <- Projects.safe_path(project, source),
             {:ok, destination} <- Projects.safe_path(project, destination),
             {:ok, hash} <-
               copy_cut_stream(
                 source,
                 destination,
                 request["context"]["cut_candidate"]["host_deadline_ms"]
               ),
             true <- hash == retained["sha256"] do
          {:cont, :ok}
        else
          _ ->
            {:halt,
             {:error, "Could not transfer exact cut presentation bytes for #{output["file"]}."}}
        end
      end)
    else
      :ok
    end
  end

  defp material(%{"material" => mat}), do: mat
  defp material([first | _]), do: material(first)
  defp material(_), do: nil

  defp printer_param(m, params) do
    Enum.find_value(get_in(m, ["params", "properties"]) || %{}, fn
      {name, %{"x-clay" => "printer"}} -> params[name]
      _ -> nil
    end)
  end

  defp go(project, plan, request, base, scene, anchors, progress, opts) do
    %{m: m} = plan
    run_dir = Runs.dir(project, base["id"])

    install =
      if Runner.needs_install?(m) do
        progress.("Installing #{m["title"]} (first run only)", nil)
        Runner.install(m)
      else
        :ok
      end

    with :ok <- install do
      progress.("Starting", 0.0)

      on_event = fn
        %{"event" => "progress", "stage" => stage} = e -> progress.(stage, e["fraction"])
        _ -> :ok
      end

      timeout = request_timeout(request, to_timeout(second: m["runtime"]["timeout_s"]))

      request =
        if request["context"]["cut_candidate"],
          do: put_in(request, ["context", "cut_candidate", "remaining_ms"], timeout),
          else: request

      case Runner.run(m, request, run_dir, on_event: on_event, timeout: timeout) do
        {:ok, result, meta} ->
          base = Map.put(base, "duration_s", meta.duration_s)
          input = first_input(request)

          case with :ok <- transfer_cut_outputs(project, request, result, run_dir),
                    do:
                      Check.check(m, result, Path.join(run_dir, "out"), input,
                        mode: request["mode"],
                        project: project,
                        findings: is_map(result["candidate"])
                      ) do
            {:ok, numbers, gate_warnings} ->
              result =
                Map.update(result, "warnings", gate_warnings, &(List.wrap(&1) ++ gate_warnings))

              finish_ok(
                project,
                plan,
                result,
                numbers,
                input,
                base,
                scene,
                anchors,
                progress,
                opts
              )

            {:error, msg} ->
              finish_failed(project, rejected(base, result, nil), "rejected", msg, plan)

            {:error, msg, finding} ->
              finish_failed(project, rejected(base, result, finding), "rejected", msg, plan)
          end

        {:error, status, msg, meta} ->
          if meta.detail, do: Logger.info("plugin #{m["id"]} #{base["id"]}: #{meta.detail}")

          finish_failed(
            project,
            Map.put(base, "duration_s", meta.duration_s),
            to_string(status),
            msg,
            plan
          )
      end
    else
      {:error, status, msg} -> finish_failed(project, base, to_string(status), msg, plan)
    end
  end

  # A cut plan the gate refused keeps its retained candidate, for inspection only, with
  # its assessment and what the gate measured. A plan never grants the exception that
  # would lift the refusal (Clay.Plugins.Check's `:connectors`).
  defp rejected(base, %{"candidate" => %{} = candidate} = result, finding) do
    admission =
      for f <- List.wrap(finding) do
        asset = Enum.find(candidate["assets"] || [], &(&1["file"] == "outputs/" <> f["file"]))
        Map.merge(f, %{"role" => asset && asset["role"], "status" => "refused"})
      end

    Map.merge(base, %{
      "outputs" => result["outputs"],
      "candidate" => Map.put(candidate, "inspection_only", true),
      "data" => result["data"] || %{},
      "admission" => admission
    })
  end

  defp rejected(base, result, _finding), do: Map.put(base, "outputs", result["outputs"])

  defp first_input(request) do
    Enum.find_value(request["inputs"], fn
      {_slot, %{"stl" => _} = o} -> o
      {_slot, [%{"stl" => _} = o | _]} -> o
      _ -> nil
    end)
  end

  ## Finishing

  defp finish_ok(project, plan, result, numbers, input, base, scene, anchors, progress, opts) do
    %{m: m} = plan
    run_dir = Runs.dir(project, base["id"])

    base =
      Map.merge(base, %{
        "summary" => result["summary"],
        "warnings" => result["warnings"] || [],
        "data" => result["data"] || %{},
        "outputs" => outputs_record(result, numbers, Path.join(run_dir, "out"))
      })

    base = if result["candidate"], do: Map.put(base, "candidate", result["candidate"]), else: base

    fit_saved = save_fit(project, result["fit"], input, base["id"])
    base = if fit_saved, do: Map.put(base, "fit_saved", fit_saved), else: base

    places? =
      plan.mode != "plan" and m["kind"] != "analyze" and
        (Enum.any?(result["outputs"] || [], &(&1["type"] in ~w(mesh scad))) or
           is_map(result["extras"]))

    if places? do
      progress.("Placing", 0.95)
      place(project, plan, result, numbers, input, base, opts)
    else
      progress.("Drawing the preview", 0.97)
      images = images(run_dir, result)

      # A plan's own picture (pieces apart, cuts numbered) says more than a look.
      preview =
        if(plan.mode == "plan", do: List.first(images)) ||
          plan_preview(project, plan, result, input, scene, anchors, run_dir) ||
          List.first(images)

      run =
        Map.merge(base, %{
          "status" => "ok",
          "preview" => preview && Path.relative_to(preview, run_dir)
        })

      done(project, run, plan, images)
    end
  end

  defp place(project, plan, result, numbers, input, base, opts) do
    %{m: m} = plan
    source = source(opts)
    target = (input && input["id"]) || m["id"]
    scene_before = File.read(Scene.path(project))

    before = checkpoint(project, "Before #{m["title"]} on #{target}", source)

    ctx = %{
      run: base["id"],
      input: input,
      mode: plan.mode,
      previous: plan.previous,
      numbers: numbers
    }

    with {:ok, placed} <- Place.place(project, m, result, ctx),
         :ok <- rendered(project, m, placed, scene_before) do
      run_dir = Runs.dir(project, base["id"])
      scene = Scene.load(project)
      drop_replaced_files(project, scene, plan.previous)
      outputs = tag_outputs(base["outputs"], placed)

      run =
        Map.merge(base, %{
          "status" => "ok",
          "placed" => Map.drop(placed, ["aliases"]),
          "outputs" => outputs,
          "baseline" => baseline(project, scene, placed),
          "before" => before,
          "hardware_items" => hardware_items(scene, placed["hardware"])
        })

      preview = preview(project, m, result, placed, run_dir)
      after_ = checkpoint(project, History.first_sentence(result["summary"]), source)

      run =
        Map.merge(run, %{
          "preview" => preview && Path.relative_to(preview, run_dir),
          "revision" => after_
        })

      done(project, run, plan, images(run_dir, result))
    else
      {:error, msg} ->
        finish_failed(
          project,
          base,
          "rejected",
          "#{m["id"]}'s output was rejected: #{msg}. Nothing changed.",
          plan
        )
    end
  end

  # Every object the run placed must render; a scad output that doesn't is
  # taken out again with its file, and the scene goes back as it was.
  defp rendered(project, m, placed, scene_before) do
    ids = Enum.reject([placed["object"] | placed["added"] ++ placed["hardware"]], &is_nil/1)

    failed =
      case Assembly.render(project, views: false, announce: ids != []) do
        {:ok, _} -> %{}
        {:error, failed} -> failed
      end

    case Enum.filter(ids, &Map.has_key?(failed, &1)) do
      [] ->
        :ok

      bad ->
        old =
          case scene_before do
            {:ok, json} -> json
            _ -> nil
          end

        :ok =
          Scene.hold(project, fn replace ->
            with :ok <- replace.(old) do
              for f <- placed["files"] || [], do: remove_copy(project, f)
              :ok
            end
          end)

        Assembly.render(project, views: false)

        {:error,
         "#{Enum.join(bad, ", ")} didn't render (#{m["id"]}): " <>
           Enum.map_join(bad, "\n", &failed[&1])}
    end
  end

  # A rerun's new .scad copies render; the replaced run's copies nothing uses now go.
  defp drop_replaced_files(_project, _scene, nil), do: :ok

  defp drop_replaced_files(project, _scene, previous) do
    Scene.hold(project, fn _replace ->
      used = MapSet.new(for %Object{source: %{"file" => f}} <- Scene.load(project).objects, do: f)

      for f <- List.wrap(previous["files"]),
          not MapSet.member?(used, f),
          do: remove_copy(project, f)

      :ok
    end)
  end

  # The names come from run.json, which the agent can write: only a root-level
  # .scad file inside the project is ever removed.
  defp remove_copy(project, name) do
    with true <- is_binary(name) and Path.basename(name) == name,
         ".scad" <- Path.extname(name),
         {:ok, path} <- Projects.safe_path(project, name) do
      File.rm(path)
    end
  end

  defp tag_outputs(outputs, placed) do
    objects =
      case placed["mode"] do
        "derive" -> [placed["object"] | placed["added"]]
        "new" -> placed["added"]
        _ -> []
      end

    meshes = Enum.filter(outputs, &(&1["type"] in ~w(mesh scad)))
    tagged = meshes |> Enum.zip(objects) |> Map.new(fn {o, id} -> {o["file"], id} end)
    Enum.map(outputs, &if(id = tagged[&1["file"]], do: Map.put(&1, "object", id), else: &1))
  end

  defp baseline(project, scene, placed) do
    for id <- [placed["object"] | placed["added"]],
        %Object{derived: %{"from" => from}} <- [id && Scene.get(scene, id)],
        sha = Stale.hash(Assembly.stl_path(project, from)),
        into: %{},
        do: {from, sha}
  end

  defp hardware_items(_scene, []), do: %{}

  defp hardware_items(scene, ids) do
    for id <- ids, %Object{source: s} <- [Scene.get(scene, id)], into: %{} do
      {id,
       if(s["length"],
         do: "#{s["item"]} x #{Clay.Plugins.Text.num(s["length"])}",
         else: s["item"]
       )}
    end
  end

  defp save_fit(project, %{} = fit, input, run_id) do
    printer = Settings.printer(project, fit["printer"]) || Settings.printer(project, nil)
    material = fit["material"] || (input && input["material"]) || "pla"
    values = fit |> Map.take(~w(press slip free hole slop note)) |> Map.put("run", run_id)

    case Settings.put_fit(project, printer["id"], material, values) do
      {:ok, saved} -> Text.fit_saved(printer, material, saved)
      {:error, msg} -> "The fit wasn't saved: #{msg}"
    end
  end

  defp save_fit(_project, _fit, _input, _run_id), do: nil

  # The sha256 proves later that an output a scene names never changed (4.7).
  defp outputs_record(result, numbers, out_dir) do
    for o <- result["outputs"] || [] do
      base = %{
        "name" => o["name"],
        "type" => o["type"],
        "file" => "out/#{o["file"]}",
        "sha256" => Runs.sha256(Path.join(out_dir, o["file"]))
      }

      case numbers[o["file"]] do
        %{} = n ->
          Map.merge(
            base,
            Map.take(n, ~w(triangles bbox closed manifold open_edges volume_mm3 components))
          )

        _ ->
          base
      end
    end
  end

  defp checkpoint(project, label, source) do
    case History.checkpoint(project, label, source) do
      {:ok, %{"n" => n}} -> n
      :unchanged -> latest(project)
      {:error, _} -> nil
    end
  end

  defp latest(project) do
    case History.list(project) do
      [%{"n" => n} | _] -> n
      [] -> nil
    end
  end

  defp images(run_dir, result) do
    for %{"type" => "image", "file" => f} <- result["outputs"] || [],
        path = Path.join([run_dir, "out", f]),
        File.regular?(path),
        do: path
  end

  ## Preview (4.4)

  defp preview(project, m, result, placed, run_dir) do
    out = Path.join(run_dir, "preview.png")
    hints = result["preview"] || %{}

    opts =
      case {m["kind"], placed} do
        {_, %{"mode" => "derive", "object" => id, "added" => []}} ->
          [
            highlight: [id],
            views: [view("Iso", [id]), Map.put(view("Close-up", [id]), "zoom", 2.5)]
          ]

        {_, %{"mode" => "derive", "object" => id, "added" => added, "hardware" => hw}} ->
          ids = [id | added] ++ hw
          [views: [view("Iso", ids)], explode: 0.6]

        {_, %{"mode" => "new", "added" => [_ | _] = added}} ->
          [
            highlight: added,
            views: [view("Iso", added), %{"preset" => "top", "title" => "Top", "fit" => added}]
          ]

        {_, %{"extras" => [_ | _] = ids}} ->
          [highlight: ids, views: [view("Iso", ids)]]

        _ ->
          [views: ["iso"]]
      end

    # A plugin can't know its outputs' final ids, so its views frame what it placed.
    placed_ids = Enum.reject([placed["object"] | placed["added"] || []], &is_nil/1)

    opts =
      opts
      |> put_hint(:views, framed(hints["views"], placed_ids))
      |> put_hint(:section, hints["section"])
      |> put_hint(:explode, hints["explode"])
      |> put_hint(:t, hints["t"])

    look(project, opts ++ [size: @preview_size, out: out])
  end

  # A plan with meshes: the run folder's meshes drawn where the input sits,
  # the input hidden.
  defp plan_preview(project, %{mode: "plan"}, result, input, scene, anchors, run_dir)
       when not is_nil(input) do
    meshes = for %{"type" => "mesh", "file" => f} <- result["outputs"] || [], do: f

    if meshes == [] do
      nil
    else
      world = Math.multiply(Scene.world_matrix(scene, input["id"], anchors, 0.0), Math.identity())
      palette = Object.part_colors()

      extra =
        for {f, i} <- Enum.with_index(meshes) do
          %{
            "id" => "plan_#{i + 1}",
            "label" => Path.rootname(f),
            "stl" => Path.join([run_dir, "out", f]),
            "matrix" => world,
            "color" => Enum.at(palette, rem(i, length(palette))),
            "alpha" => 1.0,
            "highlight" => false
          }
        end

      hints = result["preview"] || %{}

      opts =
        [
          hide: [input["id"]],
          extra: extra,
          views: [%{"title" => "Plan", "azimuth" => -60, "elevation" => 30, "fit" => "all"}]
        ]
        |> put_hint(:views, hints["views"])
        |> put_hint(:explode, hints["explode"])

      look(project, opts ++ [size: @preview_size, out: Path.join(run_dir, "preview.png")])
    end
  end

  defp plan_preview(_project, _plan, _result, _input, _scene, _anchors, _run_dir), do: nil

  defp framed(views, [_ | _] = ids) when is_list(views) do
    Enum.map(views, fn
      preset when is_binary(preset) ->
        %{"preset" => preset, "title" => preset, "fit" => ids}

      %{} = v ->
        if Map.has_key?(v, "fit") or Map.has_key?(v, "center"),
          do: v,
          else: Map.put(v, "fit", ids)

      other ->
        other
    end)
  end

  defp framed(views, _ids), do: views

  defp view(title, ids),
    do: %{"title" => title, "azimuth" => -60, "elevation" => 30, "fit" => ids}

  defp put_hint(opts, _key, nil), do: opts
  defp put_hint(opts, key, value), do: Keyword.put(opts, key, value)

  defp look(project, opts) do
    case Assembly.look(project, opts) do
      {:ok, path} ->
        path

      {:error, msg} ->
        Logger.warning("#{project.slug}: plugin preview failed: #{msg}")
        nil
    end
  end

  ## Records, cards, results

  defp base_record(plan, run_id, started, opts) do
    %{m: m} = plan

    %{
      "id" => run_id,
      "plugin" => m["id"],
      "version" => m["version"],
      "api_version" => 1,
      "manifest_sha256" => m["sha256"],
      "title" => m["title"],
      "kind" => m["kind"],
      "mode" => plan.mode,
      "source" => source(opts),
      "at" => DateTime.to_iso8601(DateTime.truncate(started, :second)),
      "args" => plan.args,
      "object" => first_object(plan),
      "rerun_of" => plan.rerun_of,
      "error" => nil,
      "host" => %{
        "openscad" => openscad_version(),
        "py_lock_sha256" =>
          Runs.sha256(Path.join(Application.fetch_env!(:clay, :py_project), "uv.lock")),
        "plugin_lock_sha256" => Runs.sha256(Path.join(m["dir"], "uv.lock"))
      }
    }
  end

  defp openscad_version do
    case :persistent_term.get({__MODULE__, :openscad}, nil) do
      nil ->
        version =
          case Clay.Process.cmd(Application.fetch_env!(:clay, :openscad), ["--version"],
                 stderr_to_stdout: true
               ) do
            {out, 0} -> out |> String.trim() |> String.replace_prefix("OpenSCAD version ", "")
            _ -> nil
          end

        :persistent_term.put({__MODULE__, :openscad}, version)
        version

      v ->
        v
    end
  rescue
    _ -> nil
  end

  defp finish_failed(project, base, status, msg, plan) do
    run = Map.merge(base, %{"status" => status, "error" => msg, "summary" => nil})
    Runs.write(project, run)
    # An agent's plan that fails is a question it asked, answered in the tool result;
    # a red card for it would tell the user something broke.
    unless run["mode"] == "plan" and run["source"] == "agent", do: card(project, run, plan)
    {:error, msg}
  end

  defp done(project, run, plan, images) do
    Runs.write(project, run)
    drop_scratch(project, run["id"])
    card(project, run, plan)
    dir = Runs.dir(project, run["id"])

    {:ok,
     Map.merge(run, %{
       "preview_path" => run["preview"] && Path.join(dir, run["preview"]),
       "images" => Enum.take(images, 2)
     })}
  end

  defp card(project, run, plan) do
    m = plan.m

    Chat.append(project, :plugin,
      run: run["id"],
      plugin: run["plugin"],
      title: run["title"],
      status: run["status"],
      mode: run["mode"],
      objects: card_objects(run),
      summary: run["summary"],
      message: run["error"],
      warnings: run["warnings"] || [],
      params: chips(m, run["params"] || %{}, Map.keys(get_in(run, ["args", "params"]) || %{})),
      image: picture(run),
      before: run["before"],
      revision: run["revision"]
    )
  end

  @doc """
  The picture that shows `run` on a phone, project-relative: one the plugin drew of
  its result (a lithophane lit from behind, labels in their colours) over the
  shaded preview, except for a plan, whose preview is the plugin's own drawing.
  """
  @spec picture(map()) :: String.t() | nil
  def picture(run) do
    drawn = Enum.find(run["outputs"] || [], &(&1["type"] == "image" and is_binary(&1["file"])))

    cond do
      run["mode"] != "plan" and drawn -> Path.join(Runs.rel(run["id"]), drawn["file"])
      run["preview"] -> Path.join(Runs.rel(run["id"]), run["preview"])
      true -> nil
    end
  end

  defp card_objects(%{"placed" => %{} = p}),
    do:
      Enum.reject(([p["object"]] ++ (p["added"] || [])) ++ (p["extras"] || []), &is_nil/1)
      |> Enum.uniq()

  defp card_objects(run), do: List.wrap(run["object"])

  @doc """
  The params a card shows, `[label, value with unit]`, at most 6, in the manifest's
  order: every one that differs from its default, and one of the first three the
  agent gave even at its default when it is a number or a word (what the plugin is
  about, such as a texture's 0.6 mm depth).
  """
  @spec chips(map(), map(), [String.t()]) :: [[String.t()]]
  def chips(m, params, given \\ []) do
    props = get_in(m, ["params", "properties"]) || %{}
    order = m["param_order"] || Enum.sort(Map.keys(props))

    for {name, i} <- Enum.with_index(order),
        p = props[name],
        Map.has_key?(params, name),
        params[name] != p["default"] or (i < 3 and name in given and headline?(params[name])),
        params[name] not in [nil, "", [], %{}] do
      [label(name), chip_value(params[name], p)]
    end
    |> Enum.take(6)
  end

  defp label(name), do: name |> String.replace("_", " ") |> String.capitalize()

  defp headline?(v), do: is_number(v) or is_binary(v)

  defp chip_value(v, %{"x-clay" => "region"}) when is_map(v), do: region_words(v)
  defp chip_value(v, p) when is_number(v), do: "#{Text.num(v)}#{unit(p["x-unit"])}"
  defp chip_value(v, _p) when is_binary(v), do: v
  defp chip_value(v, _p) when is_boolean(v), do: if(v, do: "yes", else: "no")

  defp chip_value([_ | _] = v, p) do
    cond do
      Enum.all?(v, &is_number/1) -> Enum.map_join(v, " x ", &Text.num/1) <> unit(p["x-unit"])
      Enum.all?(v, &is_binary/1) -> Enum.join(v, ", ")
      true -> "#{length(v)}"
    end
  end

  defp chip_value(_v, _p), do: "set"

  # A region as a person says it: "top", "sides except box", "a selected surface".
  defp region_words(region) do
    include = rules_words(region["include"])
    exclude = rules_words(region["exclude"])

    cond do
      include != "" and exclude != "" -> "#{include} except #{exclude}"
      include != "" -> include
      exclude != "" -> "all but #{exclude}"
      true -> "everywhere"
    end
  end

  defp rules_words(rules) when is_list(rules) and rules != [],
    do: rules |> Enum.map(&rule_words/1) |> Enum.uniq() |> Enum.join(" + ")

  defp rules_words(_), do: ""

  defp rule_words(%{"side" => side}) when is_binary(side), do: side
  defp rule_words(%{"sides" => sides}) when is_list(sides), do: Enum.join(sides, " + ")
  defp rule_words(%{"normal" => _}), do: "facing a way"
  defp rule_words(%{"box" => _}), do: "a box"
  defp rule_words(%{"z" => [lo, hi]}), do: "z #{Text.num(lo)} to #{Text.num(hi)}"
  defp rule_words(%{"inside" => ref}), do: "inside #{ref_id(ref)}"
  defp rule_words(%{"near" => ref}), do: "near #{ref_id(ref)}"
  defp rule_words(%{"selection" => _}), do: "a selected surface"
  defp rule_words(%{"component" => _}), do: "one piece"
  defp rule_words(_), do: "a region"

  defp ref_id(%{"id" => id}), do: id
  defp ref_id(id), do: to_string(id)

  defp unit(nil), do: ""
  defp unit("%"), do: "%"
  defp unit(u), do: " #{u}"

  defp source(opts), do: to_string(opts[:source] || :agent)

  defp progress_fun(m, opts) do
    on_progress = opts[:on_progress] || fn _stage, _fraction -> :ok end
    fn stage, fraction -> on_progress.("#{m["title"]}: #{stage}", fraction) end
  end

  ## Revert

  defp revert(project, id, plan, opts) do
    source = source(opts)
    title = (plan.m && plan.m["title"]) || plan.plugin
    run = Runs.get(project, plan.run)
    previous = run && run["placed"]
    # A piece or connector stands for its whole run, so name what the revert acts on.
    id =
      case Place.target(Scene.load(project), id, previous) do
        {:ok, target} -> target
        {:error, _} -> id
      end

    before = checkpoint(project, "Before removing #{title} from #{id}", source)
    # Restoring the revision before a cut's Remove would put the cut back over every
    # later edit, so nothing offers it.
    before = if run && run["mode"] == "apply", do: nil, else: before

    case Place.revert(project, id, previous) do
      {:ok, from} ->
        render =
          case Assembly.render(project, views: false) do
            {:ok, _} -> nil
            {:error, failed} -> Enum.map_join(failed, "\n", fn {k, v} -> "#{k}: #{v}" end)
          end

        n = checkpoint(project, "Removed #{title} from #{id}", source)
        Chat.append(project, :status, text: "Removed #{title} from #{id}.", level: "info")
        look = look(project, highlight: [id], views: [view("Iso", [id])], size: @preview_size)

        {:ok,
         %{
           "reverted" => id,
           "source" => from,
           "plugin" => plan.plugin,
           "title" => title,
           "before" => before,
           "revision" => n,
           "render_error" => render,
           "preview_path" => look,
           "images" => []
         }}

      {:error, msg} ->
        {:error, msg}
    end
  end

  ## Apply (docs/PLUGINS.md 4.5.6)

  # An Apply copies its candidate's exact bytes into a new run, gates them with the
  # owner's accepted additions, stages them and commits them in one scene change between
  # two revisions (`Clay.CutConnections.publish/5`). It never runs the plugin. While it
  # is in flight its run folder holds `commit.json`; `run.json` comes once it is done,
  # so `Runs.list/1` never shows half of one.
  defp apply_cut(project, plan, opts) do
    %{m: m, candidate: candidate} = plan
    Process.delete(@cancelled)

    case committed(project, candidate) do
      %{} = run ->
        {:ok, result(project, run, [])}

      nil ->
        progress = progress_fun(m, opts)
        progress.("Checking the cut", 0.0)
        :ok = Runs.prune(project)
        run_id = Runs.create(project, m["id"])
        base = base_record(plan, run_id, DateTime.utc_now(), opts)

        case commit(project, plan, base, progress) do
          {:ok, run, images} ->
            {:ok, result(project, run, images)}

          {:error, status, msg} ->
            discard(project, run_id, nil)
            File.rm(commit_path(project, run_id))
            finish_failed(project, base, status, msg, plan)
        end
    end
  end

  defp commit(project, plan, base, progress) do
    %{m: m, actor: actor, candidate: candidate} = plan
    run_dir = Runs.dir(project, base["id"])
    deadline = System.monotonic_time(:millisecond) + to_timeout(second: m["runtime"]["timeout_s"])
    remaining = fn -> max(deadline - System.monotonic_time(:millisecond), 0) end

    with :ok <- going(deadline),
         {:ok, bundle} <- pin(project, plan, base, remaining.()),
         {:ok, kept} <- retain(project, bundle, run_dir, deadline),
         :ok <- barrier(plan, :copied),
         :ok <- going(deadline),
         {:ok, numbers, warnings} <- gate(project, plan, bundle, run_dir, remaining.()),
         {:ok, staged} <- stage_cut(project, plan, bundle, base["id"]),
         {:ok, seen} <- observed(project, bundle),
         :ok <- barrier(plan, :staged),
         :ok <- going(deadline) do
      record = bundle["record"]
      input = record["inputs"]["object"]
      result = record["result"]
      progress.("Applying", 0.9)

      run =
        Map.merge(base, %{
          "object" => input["id"],
          "candidate" => Map.put(candidate, "pinned", "candidate"),
          "inputs" => %{"object" => Map.take(input, ~w(id sha256 source))},
          "params" => get_in(record, ["effective", "params"]) || %{},
          "summary" => result["summary"],
          "warnings" => List.wrap(result["warnings"]) ++ warnings,
          "data" => result["data"] || %{},
          "outputs" => cut_outputs(record, numbers, run_dir, staged.ids),
          "placed" => Map.drop(staged.placed, ["aliases"]),
          "cut" => %{"refs" => staged.ids, "selected" => staged.selected},
          "baseline" => %{staged.placed["source"] => input["sha256"]},
          "preview" => cut_preview(result)
        })

      labels =
        {"Before #{m["title"]} on #{input["id"]}", History.first_sentence(result["summary"])}

      write_commit(project, %{"run" => run, "labels" => Tuple.to_list(labels)})

      checks = %{
        descriptor: candidate,
        bundle: bundle,
        ctx: %{run: base["id"], plugin: m},
        files: kept ++ seen,
        labels: labels,
        source: run["source"]
      }

      published =
        CutConnections.publish(project, actor, staged, checks,
          barrier: &barrier(plan, &1),
          cancelled?: &cancelled?/0,
          timeout: remaining.()
        )

      with {:ok, history} <- published do
        :ok = barrier(plan, :indexed)
        run = Map.merge(run, %{"history" => history, "revision" => history["after"]})
        {:ok, finish_cut(project, run, plan, true), images(run_dir, result)}
      end
    end
  end

  # The whole bundle, pinned in the run: its evidence outlives the bundle store, and a
  # crash before the move leaves `commit.json` naming the copy for recovery to remove.
  defp pin(project, plan, base, timeout) do
    case CutPlan.copy(plan.actor, project, plan.candidate,
           timeout: timeout,
           cancelled?: &cancelled?/0
         ) do
      {:ok, %{"dir" => dir, "copy_root" => root} = bundle} ->
        write_commit(project, %{"run" => base, "copy_root" => root})
        pinned = Path.join(Runs.dir(project, base["id"]), "candidate")
        moved = File.rename(dir, pinned)
        File.rm_rf(root)
        write_commit(project, %{"run" => base})

        case moved do
          :ok ->
            {:ok, bundle |> Map.delete("copy_root") |> Map.put("dir", pinned)}

          {:error, reason} ->
            {:error, "error", "Couldn't keep the cut's bytes: #{:file.format_error(reason)}."}
        end

      {:error, %{code: "cancelled"}} ->
        {:error, "cancelled", "Cancelled, so nothing changed."}

      {:error, reason} ->
        if timed_out?(reason),
          do: out_of_time(),
          else:
            {:error, "rejected", "The cut can't be applied: #{CutConnections.explain(reason)}."}
    end
  end

  # The retained outputs, connector evidence and preview overlays, byte for byte, in
  # `out/` where a run keeps them. The staged scene's meshes name only these files.
  defp retain(project, bundle, run_dir, deadline) do
    bundle["assets"]
    |> Enum.filter(&String.starts_with?(&1["file"], ~w(outputs/ evidence/ preview/)))
    |> Enum.reduce_while({:ok, []}, fn asset, {:ok, kept} ->
      [_, name] = String.split(asset["file"], "/", parts: 2)

      with {:ok, from} <- Projects.safe_path(project, Path.join(bundle["dir"], asset["file"])),
           {:ok, to} <- Projects.safe_path(project, Path.join([run_dir, "out", name])),
           :ok <- File.mkdir_p(Path.dirname(to)),
           {:ok, hash} <- copy_cut_stream(from, to, deadline),
           true <- hash == asset["sha256"] do
        {:cont, {:ok, [{to, hash} | kept]}}
      else
        _ ->
          if System.monotonic_time(:millisecond) >= deadline,
            do: {:halt, out_of_time()},
            else:
              {:halt,
               {:error, "rejected",
                "The cut's #{name} isn't the bytes it kept, so nothing changed."}}
      end
    end)
  end

  # The run-mode gate on the exact bytes. A Snap or Press connector may reach past its
  # part only into the addition its owner accepted.
  defp gate(project, plan, bundle, run_dir, timeout) do
    record = bundle["record"]

    accepted =
      if get_in(record, ["effective", "params", "joint"]) in ~w(snap press),
        do: CutConnections.allowance(plan.actor, project, plan.candidate, timeout: timeout),
        else: {:ok, %{}}

    with {:ok, accepted} <- accepted,
         {:ok, numbers, warnings} <-
           Check.check(
             plan.m,
             record["result"],
             Path.join(run_dir, "out"),
             get_in(record, ["inputs", "object"]),
             mode: "run",
             project: project,
             connectors: accepted
           ) do
      {:ok, numbers, warnings ++ CutConnections.development_warnings(record)}
    else
      {:error, msg} when is_binary(msg) ->
        {:error, "rejected", msg}

      {:error, %{code: "stale"} = reason} ->
        {:error, "stale", "Nothing changed: #{CutConnections.explain(reason)}."}

      {:error, reason} ->
        if timed_out?(reason),
          do: out_of_time(),
          else: {:error, "rejected", "Nothing changed: #{CutConnections.explain(reason)}."}
    end
  end

  # An early refusal on the scene as it is now; the commit checks again under the lock.
  defp stage_cut(project, plan, bundle, run_id) do
    with {:ok, scene} <- Scene.read(project),
         true <- CutConnections.current?(scene, bundle) || :moved,
         {:ok, staged} <- CutConnections.stage(scene, bundle, %{run: run_id, plugin: plan.m}) do
      {:ok, staged}
    else
      :moved -> {:error, "stale", CutConnections.moved()}
      {:error, msg} -> {:error, "rejected", msg}
    end
  end

  defp observed(project, bundle) do
    case CutConnections.observed(project, bundle) do
      {:ok, files} -> {:ok, files}
      {:error, msg} -> {:error, "rejected", msg}
    end
  end

  defp cut_outputs(record, numbers, run_dir, ids) do
    objects =
      for %{"ref" => ref, "output" => %{"file" => file}} <- record["outputs"],
          is_binary(ref),
          into: %{},
          do: {"out/" <> file, ids[ref]}

    record["result"]
    |> outputs_record(numbers, Path.join(run_dir, "out"))
    |> Enum.map(&if(id = objects[&1["file"]], do: Map.put(&1, "object", id), else: &1))
  end

  defp cut_preview(result) do
    Enum.find_value(result["outputs"] || [], fn
      %{"type" => "image", "file" => file} -> "out/" <> file
      _ -> nil
    end)
  end

  # Render, card, then `run.json`, then `commit.json` goes: recovery after a crash
  # anywhere in between finds the card and posts none.
  defp finish_cut(project, run, plan, card?) do
    render_error =
      case Assembly.render(project, views: false) do
        {:ok, _} -> nil
        {:error, failed} -> Enum.map_join(failed, "\n", fn {k, v} -> "#{k}: #{v}" end)
      end

    run = Map.merge(run, %{"status" => "ok", "render_error" => render_error})
    if card?, do: card_once(project, run, plan)
    Runs.write(project, run)
    File.rm(commit_path(project, run["id"]))
    drop_scratch(project, run["id"])
    run
  end

  # What only a running plugin reads. A failed run keeps it, for a debug, and gets pruned.
  # A neighbour copy can be a textured part near 50 MB, and a revision can keep a run for good.
  defp drop_scratch(project, run_id) do
    dir = Runs.dir(project, run_id)
    File.rm_rf(Path.join(dir, "work"))

    with {:ok, files} <- File.ls(Path.join(dir, "in")) do
      for "neighbour-" <> _ = file <- files, do: File.rm(Path.join([dir, "in", file]))
    end
  end

  defp result(project, run, images) do
    dir = Runs.dir(project, run["id"])

    Map.merge(run, %{
      "preview_path" => run["preview"] && Path.join(dir, run["preview"]),
      "images" => Enum.take(images, 2)
    })
  end

  # The Apply of `candidate` the live scene already holds: the same one again changes
  # nothing.
  defp committed(project, candidate) do
    with {:ok, scene} <- Scene.read(project) do
      scene.objects
      |> Enum.flat_map(&List.wrap(&1.derived && &1.derived["run"]))
      |> Enum.uniq()
      |> Enum.find_value(fn id ->
        case Runs.get(project, id) do
          %{"mode" => "apply", "status" => "ok", "candidate" => %{} = c} = run ->
            if Map.take(c, ~w(id manifest_sha256)) == candidate, do: run

          _ ->
            nil
        end
      end)
    else
      _ -> nil
    end
  end

  defp going(deadline) do
    cond do
      cancelled?() -> {:error, "cancelled", "Cancelled, so nothing changed."}
      System.monotonic_time(:millisecond) >= deadline -> out_of_time()
      true -> :ok
    end
  end

  defp out_of_time, do: {:error, "timeout", "The cut ran out of time, so nothing changed."}

  # The candidate transport runs out of time either in a budget check or in its CLI.
  defp timed_out?(%{code: "deadline"}), do: true
  defp timed_out?({:transport, "timed out"}), do: true
  defp timed_out?(_reason), do: false

  # `Clay.Plugins.cancel/1` asks by message; once seen, it stays asked.
  defp cancelled? do
    receive do
      :clay_plugin_cancel -> Process.put(@cancelled, true)
    after
      0 -> :ok
    end

    Process.get(@cancelled, false)
  end

  # The card, then a mark in `commit.json` that it was posted, so recovery never posts
  # a second one.
  defp card_once(project, run, plan) do
    card(project, run, plan)
    path = commit_path(project, run["id"])

    with {:ok, body} <- File.read(path),
         {:ok, %{} = commit} <- Jason.decode(body),
         do: write_commit(project, Map.put(commit, "carded", true))
  end

  defp commit_path(project, id), do: Path.join(Runs.dir(project, id), "commit.json")

  defp write_commit(project, %{"run" => %{"id" => id}} = commit) do
    path = commit_path(project, id)
    tmp = "#{path}.#{System.unique_integer([:positive])}.tmp"
    File.write!(tmp, Jason.encode_to_iodata!(commit, pretty: true))
    File.rename!(tmp, path)
  end

  # Only what run `id` owns: its pinned and copied bytes, and the hidden copy a crash
  # left in the bundle store. `commit.json` is a file anyone can write, so a copy is
  # removed only where `Clay.CutPlan.copy/4` makes them.
  defp discard(project, id, copy_root) do
    dir = Runs.dir(project, id)
    for sub <- ~w(out candidate work), do: File.rm_rf(Path.join(dir, sub))

    with root when is_binary(root) <- copy_root,
         ".copy-" <> _ <- Path.basename(root),
         {:ok, store} <- Projects.safe_path(project, Project.path(project, "cut_candidates")),
         true <- Path.dirname(root) == store do
      File.rm_rf(root)
    end

    :ok
  end

  @doc """
  Finishes every Apply a crash left in flight, the runs whose folder still holds
  `commit.json`. One the live scene names is published: it gets its After revision
  unless one already names it, then its render, card and `run.json`, each once. One
  only a revision names was published, then taken back out; it is recorded as done.
  One nothing names never changed the scene: its bytes go and it is recorded as
  interrupted. `execute/3` calls this before every run on the project.
  """
  @spec recover(Project.t()) :: :ok
  def recover(%Project{} = project) do
    for path <- Path.wildcard(Path.join(Runs.root(project), "*/commit.json")),
        id = path |> Path.dirname() |> Path.basename(),
        Regex.run(Runs.id_pattern(), id) == [id],
        {:ok, body} <- [File.read(path)],
        {:ok, %{"run" => %{"id" => ^id} = run} = commit} <- [Jason.decode(body)] do
      try do
        resume(project, commit, run)
      rescue
        # One Apply that can't be finished now (a full disk, a malformed record) never
        # stops the project's other runs, and the next run tries it again.
        error ->
          Logger.warning("plugin apply #{id}: can't recover it yet: #{Exception.message(error)}")
      end
    end

    :ok
  end

  defp resume(project, commit, run) do
    id = run["id"]
    plan = %{m: Clay.Plugins.Registry.catalog().plugins[run["plugin"]] || %{}}
    source = if run["source"] in ~w(agent user), do: run["source"], else: "user"

    carded? =
      commit["carded"] == true or
        Enum.any?(Chat.history(project), &(&1["kind"] == "plugin" and &1["run"] == id))

    after_label = List.last(List.wrap(commit["labels"]))

    cond do
      names?(Scene.path(project), id) ->
        after_ =
          History.hold(project, source, fn save ->
            with [] <- naming(project, id),
                 {:ok, n} <- revision(project, save.(after_label)) do
              n
            else
              [n | _] -> n
              {:error, _} -> nil
            end
          end)

        history = %{"before" => before(project, after_), "after" => after_}
        run = Map.merge(run, %{"history" => history, "revision" => after_})
        finish_cut(project, run, plan, not carded?)

      (named = naming(project, id)) != [] ->
        after_ = List.first(named)
        history = %{"before" => before(project, after_), "after" => after_}
        run = Map.merge(run, %{"status" => "ok", "history" => history, "revision" => after_})
        unless carded?, do: card_once(project, run, plan)
        Runs.write(project, run)
        File.rm(commit_path(project, id))

      true ->
        discard(project, id, commit["copy_root"])
        msg = "Interrupted before the scene changed; nothing changed."
        run = Map.merge(run, %{"status" => "error", "error" => msg, "summary" => nil})
        unless carded?, do: card_once(project, run, plan)
        Runs.write(project, run)
        File.rm(commit_path(project, id))
    end
  end

  defp names?(path, id) do
    case File.read(path) do
      {:ok, text} -> id in List.flatten(Regex.scan(Runs.id_pattern(), text))
      {:error, _} -> false
    end
  end

  # The revisions whose scene names run `id`, oldest first.
  defp naming(project, id) do
    for path <- Path.wildcard(Path.join(History.dir(project), "*/scene.json")),
        {n, ""} <- [Integer.parse(path |> Path.dirname() |> Path.basename())],
        names?(path, id) do
      n
    end
    |> Enum.sort()
  end

  defp before(_project, nil), do: nil

  defp before(project, n) do
    project
    |> History.list()
    |> Enum.map(& &1["n"])
    |> Enum.filter(&(&1 < n))
    |> Enum.max(fn -> nil end)
  end

  defp revision(project, saved) do
    case saved do
      {:ok, %{"n" => n}} -> {:ok, n}
      :unchanged -> {:ok, latest(project)}
      {:error, _} = error -> error
    end
  end

  if @test_support do
    # A test holds an Apply at `point` until it sends `{:cut_continue, ref}`, or until it
    # exits.
    defp barrier(%{barrier: controller}, point) when is_pid(controller) do
      ref = Process.monitor(controller)
      send(controller, {:cut_barrier, point, self(), ref})

      receive do
        {:cut_continue, ^ref} -> Process.demonitor(ref, [:flush])
        {:DOWN, ^ref, :process, _pid, _reason} -> :ok
      end

      :ok
    end
  end

  defp barrier(_plan, _point), do: :ok
end
