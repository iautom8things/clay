defmodule Clay.CutConnections do
  @moduledoc """
  Stages a retained cut candidate as scene data without saving it (docs/PLUGINS.md,
  "Staging a cut"). `stage/3` reads the producer's own record from a bundle that
  `Clay.CutPlan.lookup/4` verified: its outputs with their roles and `@cut` references,
  its connections and the selected half. Run's `outputs` drop print and id fields, so
  staging never reads them.

  The input keeps its id and becomes model piece 0. Its old geometry moves to a hidden
  `<id>_src`, as `Clay.Plugins.Place` derives. The other model pieces and the connectors
  are new parts pinned to it. Each connector carries the one `cut_connection` record of
  how it joins its hosts, and each Snap key latches into each host with its own relation.

  Every reference is checked across the whole result before any resolves. Final ids come
  from Place's uniquing against the scene and everything staged, and only declared
  identity fields resolve: relation ends, `flex.body`, connection hosts and connector,
  and the selected half. Purpose text and paths stay as written. A Glue, None or legacy
  candidate's placement evidence, the `place` its run would have returned, goes in as
  Place's ordinary additions with their aliases.

  Staging grants nothing. It is not admission, owner consent or qualification, and
  development Snap and Press stay not ready.

  Once applied, `check/3` says from the bytes alone whether a connector still fits
  the hosts its cut made, and `reprint/3` exports one stored replacement for it
  (docs/ASSEMBLY.md 4.6).
  """

  alias Clay.{Authz, CutPlan, Export, History, Project, Projects, SafePath, Scene}
  alias Clay.CutPlan.Inspections
  alias Clay.Plugins.{Place, Runs}
  alias Clay.Scene.Object

  @ref ~r/\A@cut\/(0|[1-9][0-9]*)\/(model-piece|connector)\/(0|[1-9][0-9]*)\z/
  @sha ~r/\A[0-9a-f]{64}\z/
  @identity %{"translate" => [0, 0, 0], "rotate" => [0, 0, 0]}
  @typed ~w(snap press)
  @print ~w(rotate plate material test spares)

  @type staged :: %{
          scene: Scene.t(),
          placed: Place.placed(),
          ids: %{String.t() => String.t()},
          selected: String.t() | nil
        }

  @doc """
  Stages `bundle` into `scene` as the outputs of run `ctx.run` of plugin `ctx.plugin`
  (its manifest). Returns `{:ok, staged}`: the staged scene, Place's `placed` record,
  the map from each `@cut` reference to its final id and the selected half's id. Any
  refusal is `{:error, reason}`, and `scene` is never saved either way.
  """
  @spec stage(Scene.t(), map(), %{run: String.t(), plugin: map()}) ::
          {:ok, staged()} | {:error, String.t()}
  def stage(%Scene{} = scene, %{"record" => %{} = record} = bundle, %{run: run, plugin: m})
      when is_binary(run) do
    with {:ok, input} <- input(scene, record, m),
         {:ok, defs} <- definitions(record, bundle["assets"]),
         {:ok, family} <- family(record, bundle["assets"]),
         {:ok, connections} <- connections(record, defs, family),
         {:ok, selected} <- selected(record, defs) do
      {staged, src} = Place.aside(scene, input, m["title"])
      ids = allocate(staged, input, defs, connections)
      ctx = %{run: run, m: m, bundle: bundle}

      with {:ok, staged, placed} <-
             staged
             |> build(input, src, defs, connections, ids, ctx)
             |> relate(record, connections, family, ids, input),
           :ok <- validate(staged),
           do: {:ok, %{scene: staged, placed: placed, ids: ids, selected: ids[selected]}}
    end
  rescue
    _error in [MatchError, FunctionClauseError, BadMapError, KeyError, ArgumentError] ->
      {:error, "The cut candidate's record is malformed, so nothing was staged."}
  end

  def stage(_scene, _bundle, _ctx),
    do: {:error, "Staging needs a verified cut candidate, its run and its plugin."}

  @doc """
  The additions an owner accepted for a retained candidate's connectors, for
  `Clay.Plugins.Check`'s `:connectors`: `%{file => %{"sha256", "input_sha256", "min",
  "max"}}`, the box of each connector's actual `connector_added` patch around the input
  it was cut from. A connector that adds nothing outside the source gets none.

  It looks the candidate up itself and needs `actor`'s current accepted inspection of
  it, with Allow exterior changes on, read through
  `Clay.CutPlan.Inspections.checked_read/4`; `opts` go to both. A plugin's own claim,
  a bigger box or a plan id grants nothing. Without that state it refuses, so the
  ordinary growth gate stands. `:lookup` and `:checked_read` may override the I/O
  adapters, defaulting to `CutPlan.lookup/4` and `Inspections.checked_read/4`.

  A connector whose profile isn't released for production (`production_apply`) refuses
  too, whatever was accepted. Only a test's synthetic inspection applies one.
  """
  @spec allowance(term(), Clay.Project.t(), map(), keyword()) ::
          {:ok, %{String.t() => map()}} | {:error, term()}
  def allowance(actor, project, descriptor, opts \\ []) do
    lookup = Keyword.get(opts, :lookup, &CutPlan.lookup/4)
    checked_read = Keyword.get(opts, :checked_read, &Inspections.checked_read/4)

    with {:ok, bundle} <-
           lookup.(actor, project, descriptor, Keyword.take(opts, [:timeout])),
         {:ok, %{accepted: true, exterior: true, binding: %{candidate: candidate}} = state} <-
           checked_read.(actor, project, descriptor, opts),
         true <- candidate == Map.take(bundle, ~w(id manifest_sha256)) || :mismatch,
         record = bundle["record"],
         true <-
           (released?(record) or state.synthetic or Clay.Hosted.owner_mode?()) ||
             {:development, record},
         {:ok, defs} <- definitions(record, bundle["assets"]),
         {:ok, family} <- family(record, bundle["assets"]),
         true <- family in @typed || :untyped,
         {:ok, connections} <- connections(record, defs, family) do
      additions(bundle, defs, connections, get_in(record, ["inputs", "object", "sha256"]))
    else
      {:ok, _not_accepted} -> {:error, "The candidate's exterior changes aren't accepted."}
      :mismatch -> {:error, "The accepted inspection is of another candidate."}
      {:development, record} -> {:error, development(record)}
      :untyped -> {:error, "Only a Snap or Press connector can reach past its part."}
      {:error, _} = error -> error
    end
  rescue
    _error in [MatchError, FunctionClauseError, BadMapError, KeyError, ArgumentError] ->
      {:error, "The cut candidate's record is malformed, so nothing was allowed."}
  end

  @doc """
  Commits `staged`, which `stage/3` made from `checks.bundle` with `checks.ctx`, in one
  scene change between two History revisions. Each lock is taken once, in this order:

    1. History (`Clay.History.hold/3`).
    2. `actor`'s accepted inspection of the candidate, read through
       `Clay.CutPlan.Inspections.checked_read/4`. A covered write that began before it
       settles makes it refuse. Then a last cancel check, the write authorization, and
       every file in `checks.files` must still hash as it did.
    3. `Clay.Scene.change/2`, whose callback requires the live scene to be the one the
       candidate was planned on, stages again on it and requires the same result, then
       saves the Before revision and returns the staged scene. The rename that saves it
       publishes the cut.

  The After revision is saved while History is still held. `checks` also holds the
  `descriptor`, `labels` (`{before, after}`) and History's `source`. `opts`:
  `:barrier` (`fun.(point)`, a test's pause), `:cancelled?` (`fun.()`), and `:timeout`
  and `:server` for the read.

  Returns `{:ok, %{"before" => n, "after" => n}}`, either nil when History saved
  nothing, or `{:error, status, message}` with the scene unchanged.
  """
  @spec publish(Clay.Project.t(), term(), staged(), map(), keyword()) ::
          {:ok, map()} | {:error, String.t(), String.t()}
  def publish(project, actor, staged, checks, opts \\ []) do
    pause = Keyword.get(opts, :barrier, fn _point -> :ok end)
    cancelled? = Keyword.get(opts, :cancelled?, fn -> false end)
    {before_label, after_label} = checks.labels

    History.hold(project, checks.source, fn save ->
      :ok = pause.(:locked)

      with :ok <-
             chosen(actor, project, checks.descriptor, Keyword.take(opts, [:timeout, :server])),
           :ok <-
             if(cancelled?.(),
               do: {:error, "cancelled", "Cancelled, so nothing changed."},
               else: :ok
             ),
           :ok <- writable(actor, project),
           :ok <- unchanged(checks.files),
           :ok <- pause.(:guarded),
           {:ok, before} <-
             swap(
               project,
               staged,
               checks,
               fn -> revision(project, save.(before_label)) end,
               pause
             ) do
        :ok = pause.(:published)

        after_ =
          case revision(project, save.(after_label)) do
            {:ok, n} -> n
            {:error, _} -> nil
          end

        {:ok, %{"before" => before, "after" => after_}}
      end
    end)
  end

  defp chosen(actor, project, descriptor, opts) do
    case Inspections.checked_read(actor, project, descriptor, opts) do
      {:ok, %{accepted: true, binding: %{candidate: ^descriptor}}} ->
        :ok

      {:ok, _state} ->
        {:error, "rejected", "The cut's inspection isn't accepted, so nothing changed."}

      {:error, %{code: "deadline"}} ->
        {:error, "timeout", "The cut ran out of time, so nothing changed."}

      {:error, %{code: "stale"} = reason} ->
        {:error, "stale", "Nothing changed: #{explain(reason)}."}

      {:error, reason} ->
        {:error, "rejected", "Nothing changed: #{explain(reason)}."}
    end
  end

  defp writable(actor, project) do
    case Authz.authorize(actor, :write, project) do
      :ok -> :ok
      _ -> {:error, "rejected", "This project isn't yours to change, so nothing changed."}
    end
  end

  defp unchanged(files) do
    case Enum.find(files, fn {path, sha} -> Runs.sha256(path) != sha end) do
      nil ->
        :ok

      {path, _sha} ->
        {:error, "stale",
         "#{Path.basename(path)} changed since the cut was planned, so nothing changed. Plan it again."}
    end
  end

  defp swap(project, staged, checks, before, pause) do
    project
    |> Scene.change(fn live ->
      with true <- current?(live, checks.bundle) || {:error, moved()},
           {:ok, again} <- stage(live, checks.bundle, checks.ctx),
           true <-
             Map.take(again, [:placed, :ids, :selected]) ==
               Map.take(staged, [:placed, :ids, :selected]) ||
               {:error, "The cut stages differently now, so nothing changed. Plan it again."},
           {:ok, n} <- before.() do
        :ok = pause.(:renaming)
        {:ok, again.scene, n}
      end
    end)
    |> case do
      {:ok, n} -> {:ok, n}
      {:error, msg} -> {:error, if(msg == moved(), do: "stale", else: "rejected"), msg}
    end
  end

  defp revision(project, saved) do
    case saved do
      {:ok, %{"n" => n}} ->
        {:ok, n}

      :unchanged ->
        {:ok, with([%{"n" => n} | _] <- History.list(project), do: n, else: (_ -> nil))}

      {:error, _} = error ->
        error
    end
  end

  @doc "Whether `scene` is, byte for byte, the canonical scene `bundle`'s candidate was planned on."
  @spec current?(Scene.t(), map()) :: boolean()
  def current?(%Scene{} = scene, bundle) do
    case Enum.filter(List.wrap(bundle["assets"]), &(&1["role"] == "canonical-scene")) do
      [%{"sha256" => sha}] -> sha256(Scene.canonical(scene)) == sha
      _ -> false
    end
  end

  @doc "Why an Apply on a changed scene refuses."
  def moved,
    do: "The scene changed since this cut was planned, so nothing changed. Plan it again."

  @doc """
  The live files `bundle`'s capture observed, as `{:ok, [{path, sha256}]}`: the input's render
  as the cut read it, then each scene object's render and every source, dependency and
  literal import the capture kept, the hardware catalog and the generated library. What
  the capture couldn't hash isn't here: `freshness/2` turns it into notices. A bundle
  whose own record of what it observed is missing or changed refuses.
  """
  @spec observed(Clay.Project.t(), map()) ::
          {:ok, [{Path.t(), String.t()}]} | {:error, String.t()}
  def observed(project, bundle) do
    with {:ok, rows} <- observations(bundle) do
      {checked, _unchecked} = observed(project, bundle, rows)
      {:ok, checked}
    end
  end

  @doc """
  The freshness check (docs/COMPLIANCE.md "Cut inspection"). Each inspection step runs
  it, and so does Apply's read under the History lock: the live scene must be, byte for
  byte, the canonical scene `bundle`'s candidate was planned on, and every file in
  `observed/2` must hash as it did then.

  Returns `{:ok, notices}`, one for each input the plan saw but couldn't hash: an include
  it couldn't resolve, a file outside the project's roots, a computed import, a mesh it
  couldn't read. Clay can't confirm those are unchanged, so each is a `%{object, source,
  text}` for the owner to judge, never a refusal. Anything that changed is
  `{:error, %{code: "stale", stage: "freshness", reasons: reasons}}`, a reason each.
  """
  @spec freshness(Clay.Project.t(), map()) :: {:ok, [map()]} | {:error, map()}
  def freshness(project, bundle) do
    with {:ok, rows} <- observations(bundle) do
      {checked, unchecked} = observed(project, bundle, rows)

      scene =
        case Scene.read(project) do
          {:ok, scene} -> current?(scene, bundle)
          {:error, _} -> false
        end

      changed =
        if(scene, do: [], else: [stale("scene", "the scene")]) ++
          for {path, sha} <- checked,
              Runs.sha256(path) != sha,
              uniq: true,
              do: stale("file", shown(project, path))

      if changed == [],
        do: {:ok, unchecked |> Enum.map(&notice(project, &1)) |> Enum.uniq()},
        else: {:error, %{code: "stale", stage: "freshness", reasons: changed}}
    else
      {:error, _} ->
        {:error,
         %{
           code: "stale",
           stage: "freshness",
           reasons: [stale("bundle", "what its plan observed")]
         }}
    end
  end

  defp observations(bundle) do
    with [%{"file" => file, "sha256" => sha}] <-
           Enum.filter(bundle["assets"], &(&1["role"] == "observed-objects")),
         {:ok, body} <- File.read(Path.join(bundle["dir"], file)),
         true <- sha256(body) == sha,
         {:ok, rows} when is_list(rows) <- Jason.decode(body) do
      {:ok, rows}
    else
      _ -> {:error, "The cut no longer has what its plan observed, so nothing changed."}
    end
  end

  # What the plan hashed, as `{path, sha256}`, and what it saw but couldn't hash.
  defp observed(project, bundle, rows) do
    input = get_in(bundle, ["record", "inputs", "object"])

    live = %{
      "hardware-catalog" => Application.app_dir(:clay, "priv/hardware/index.json"),
      "generated-library" => Clay.ScadLib.path(project)
    }

    observations =
      for %{} = row <- rows,
          {kind, observation} <-
            if(row["id"] == input["id"], do: [], else: [{:render, row["render"]}]) ++
              Enum.map(List.wrap(get_in(row, ["source_evidence", "files"])), &{:source, &1}),
          is_map(observation),
          do: {row["id"], kind, observation}

    {seen, unseen} =
      Enum.split_with(observations, fn {_id, _kind, observation} ->
        match?(
          %{"status" => "captured", "source" => "/" <> _, "asset" => %{"sha256" => _}},
          observation
        )
      end)

    seen = for {_id, _kind, o} <- seen, do: {o["source"], o["asset"]["sha256"]}

    shared =
      for %{"role" => role, "sha256" => sha} <- bundle["assets"],
          path = live[role],
          do: {path, sha}

    checked = [{Clay.Assembly.stl_path(project, input["id"]), input["sha256"]}] ++ seen ++ shared
    {checked, Enum.uniq(unseen)}
  end

  defp stale(field, what),
    do: %{stage: "freshness", field: field, value: what, bound: "as it was when planned"}

  defp notice(_project, {id, :render, _observation}),
    do: notice(id, id, "#{id}'s mesh is")

  defp notice(project, {id, :source, observation}) do
    source = observation["reference"] || shown(project, observation["source"])

    case observation["kind"] do
      "computed" ->
        notice(id, source, "the files #{source} imports by a computed name are", "one")

      "unscanned" ->
        notice(
          id,
          source,
          "the files #{source} includes or imports (it's too big to scan) are",
          "one"
        )

      "import" ->
        %{
          object: id,
          source: source,
          text:
            "Clay couldn't find #{source}, which #{id} imports. If it appears later, plan again."
        }

      _ when is_map_key(observation, "reference") ->
        notice(id, source, "#{source}, which #{id} includes from a library path, is")

      _ ->
        notice(id, source, "#{source}, which #{id} uses, is")
    end
  end

  defp notice(id, source, what, changed \\ "it"),
    do: %{
      object: id,
      source: source,
      text:
        "Clay can't confirm #{what} unchanged since the plan. If #{changed} changed, plan again."
    }

  # A path as the owner knows it: inside the project, from its folder (as written or
  # resolved); else its name.
  defp shown(project, path) when is_binary(path) do
    roots =
      case Projects.safe_path(project, ".") do
        {:ok, root} -> [Path.expand(project.dir), root]
        :error -> [Path.expand(project.dir)]
      end

    Enum.find_value(roots, Path.basename(path), fn root ->
      relative = Path.relative_to(path, root)
      if Path.type(relative) == :relative, do: relative
    end)
  end

  defp shown(_project, _path), do: "a file"

  ## Stored connectors

  @doc """
  Whether cut connector `id` still fits the hosts its cut made, from the bytes
  alone: its mesh and each host's, read inside the project with no link on the
  way, hash to what the cut recorded, and so does the pair fingerprint recomputed
  from those hashes. Returns `{:ok, %{object, stl, connection}}` (the connector,
  its mesh's path and its `cut_connection`) or `{:error, kind, message}`: `kind`
  is `:not_connector`, `:missing` (the saved connector is gone or changed) or
  `:incompatible` (a host or the pairing changed).
  """
  @spec check(Project.t(), Scene.t(), String.t()) ::
          {:ok, %{object: Object.t(), stl: Path.t(), connection: map()}}
          | {:error, :not_connector | :missing | :incompatible, String.t()}
  def check(%Project{} = project, %Scene{} = scene, id) do
    with {:ok, key, cc} <- connector(scene, id),
         :ok <- own_run(key, cc),
         {:ok, stl, sha} <- mesh(project, key, :missing),
         :ok <- same(sha, cc["connector_sha256"], :missing, "The saved bytes of #{id} changed"),
         {:ok, hosts} <- hosts(project, scene, cc) do
      pair = Object.pair_sha256(sha, hosts)

      with :ok <- same(pair, cc["pair_sha256"], :incompatible, "The pairing of #{id} changed"),
           do: {:ok, %{object: key, stl: stl, connection: cc}}
    end
  end

  defp connector(scene, id) do
    case Scene.get(scene, id) do
      %Object{role: "part", cut_connection: %{} = cc} = key ->
        {:ok, key, cc}

      _ ->
        case for(
               %Object{cut_connection: %{"hosts" => hosts}} = k <- scene.objects,
               Enum.any?(hosts, &(&1["id"] == id)),
               do: k.id
             ) do
          [] ->
            {:error, :not_connector,
             "#{id} isn't a cut connector, so there is no saved one to reprint."}

          keys ->
            {:error, :not_connector,
             "#{id} is a host of #{Enum.join(keys, " and ")}: reprint #{hd(keys)} instead."}
        end
    end
  end

  # A later plugin run on the connector gives it another run's mesh.
  defp own_run(%Object{derived: %{"run" => run}}, %{"run" => run}), do: :ok

  defp own_run(%Object{id: id} = key, _cc) do
    by = (key.derived || %{})["plugin"] || "a later change"

    {:error, :incompatible,
     "#{id} was changed by #{by} after its cut#{consequence(:incompatible)}"}
  end

  defp mesh(project, %Object{id: id, source: %{"type" => "mesh", "file" => file}}, kind) do
    with {:ok, path} <- SafePath.resolve(project.dir, file),
         true <- File.regular?(path) do
      {:ok, path, Runs.sha256(path)}
    else
      _ -> {:error, kind, "#{id}'s mesh #{file} is gone#{consequence(kind)}"}
    end
  end

  defp mesh(_project, %Object{id: id}, _kind),
    do: {:error, :incompatible, "#{id} no longer prints from a mesh#{consequence(:incompatible)}"}

  defp hosts(project, scene, cc) do
    Enum.reduce_while(cc["hosts"] || [], {:ok, []}, fn %{"id" => id, "sha256" => want},
                                                       {:ok, acc} ->
      with %Object{role: "part"} = host <- Scene.get(scene, id),
           {:ok, _path, sha} <- mesh(project, host, :incompatible),
           :ok <- same(sha, want, :incompatible, "Host #{id} changed") do
        {:cont, {:ok, acc ++ [sha]}}
      else
        {:error, _kind, _msg} = error -> {:halt, error}
        _ -> {:halt, {:error, :incompatible, "Host #{id} is gone#{consequence(:incompatible)}"}}
      end
    end)
  end

  defp same(sha, sha, _kind, _what) when is_binary(sha), do: :ok

  defp same(_got, _want, kind, what),
    do: {:error, kind, "#{what} since the cut#{consequence(kind)}"}

  defp consequence(:missing), do: ", so there is no compatible connector to reprint."

  defp consequence(:incompatible),
    do:
      ", so Clay can't claim a reprint fits. Take that change back first (history or plugin_run revert), then reprint."

  @doc """
  Exports one replacement for cut connector `id`: exactly the bytes its cut
  saved, one copy and no spare, with the print settings and rotation a full
  export gives it, as a new package of scope `replacement` (`Clay.Export.run/2`).
  It runs no plugin, renders nothing, recuts nothing and writes no scene, host,
  run or latest export. It refuses in hosted Clay, when `check/3` fails, and for a
  connector with print extras, which only a full export's plugins write. `opts`:
  `printer`, `slice`, `on_progress`, `barrier`, and `predecessor`, the replacement
  of this connector and pairing that the new one follows (`Clay.Export.again/3`).
  """
  @spec reprint(Project.t(), String.t(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def reprint(project, id, opts \\ [])

  def reprint(%Project{} = project, id, opts) when is_binary(id) do
    with :ok <- Clay.Hosted.local_only(),
         {:ok, scene} <- Scene.read(project),
         {:ok, stored} <- checked(project, scene, id),
         :ok <- no_extras(stored.object),
         :ok <- follows(project, stored, opts[:predecessor]) do
      Export.run(project, Keyword.put(opts, :replacement, Map.put(stored, :scene, scene)))
    end
  end

  def reprint(%Project{}, _id, _opts),
    do: {:error, "connector is the id of the cut connector to reprint."}

  defp checked(project, scene, id) do
    case check(project, scene, id) do
      {:ok, stored} -> {:ok, stored}
      {:error, _kind, message} -> {:error, message}
    end
  end

  defp no_extras(%Object{id: id, print: %{"extras" => extras}}) when extras not in [nil, %{}, []],
    do:
      {:error,
       "#{id} has print extras, which only a full export's plugins write, so a reprint couldn't print it the same way. Export the whole design (export_print), or take the extras off #{id} first."}

  defp no_extras(%Object{}), do: :ok

  defp follows(_project, _stored, nil), do: :ok

  defp follows(project, %{object: %Object{id: id}, connection: cc}, predecessor) do
    pair = cc["pair_sha256"]
    candidate = cc["candidate"]

    case Export.get(project, predecessor) do
      {:ok,
       %{
         "scope" => "replacement",
         "connection" => %{"connector" => ^id, "pair_sha256" => ^pair, "candidate" => ^candidate}
       }} ->
        :ok

      {:ok, _} ->
        {:error,
         "Export #{predecessor} isn't a replacement of the cut #{id} belongs to now, so a replacement can't follow it. reprint_connector makes a new one."}

      {:error, reason} ->
        {:error, Export.refusal(project, predecessor, reason)}
    end
  end

  @doc "A refusal from the candidate transport or the inspection owner, in words."
  @spec explain(term()) :: String.t()
  def explain(%{stage: "freshness", reasons: [%{value: what} | _]}),
    do: "#{what} changed since this cut was planned, so plan it again"

  def explain(%{reason: reason}) when is_binary(reason), do: reason
  def explain(%{field: field, value: value}), do: "the #{field} is #{value}"
  def explain(:forbidden), do: "this project isn't yours to change"
  def explain(reason) when is_binary(reason), do: reason
  def explain(reason), do: inspect(reason)

  defp sha256(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

  defp additions(bundle, defs, connections, input) do
    patches =
      case get_in(bundle, ["record", "geometry", "exterior_patches"]) do
        %{"status" => "captured", "connections" => rows} -> Map.new(rows, &{&1["connection"], &1})
        _ -> %{}
      end

    Enum.reduce_while(connections, {:ok, %{}}, fn
      %{"connector" => nil}, acc ->
        {:cont, acc}

      %{"connector" => ref, "index" => i}, {:ok, acc} ->
        case added_box(bundle, get_in(patches, [i, "connector_added"])) do
          :none ->
            {:cont, {:ok, acc}}

          {:ok, lo, hi} ->
            d = defs[ref]
            box = %{"sha256" => d.sha256, "input_sha256" => input, "min" => lo, "max" => hi}
            {:cont, {:ok, Map.put(acc, d.output["file"], box)}}

          :error ->
            {:halt, {:error, "The candidate retains no exact addition for connection #{i}."}}
        end
    end)
  end

  # The patch's vertices, from the retained bytes with the retained hash.
  defp added_box(_bundle, %{"empty" => true}), do: :none

  defp added_box(bundle, %{"empty" => false, "vertices" => %{"file" => file, "dtype" => "<f8"}}) do
    name = "geometry/" <> file

    with [%{"sha256" => sha}] <- Enum.filter(bundle["assets"], &(&1["file"] == name)),
         {:ok, bytes} <- File.read(Path.join(bundle["dir"], name)),
         true <- :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower) == sha,
         [_ | _] = points <-
           for(<<x::little-float-64, y::little-float-64, z::little-float-64 <- bytes>>,
             do: [x, y, z]
           ) do
      {:ok, Enum.map(0..2, fn a -> points |> Enum.map(&Enum.at(&1, a)) |> Enum.min() end),
       Enum.map(0..2, fn a -> points |> Enum.map(&Enum.at(&1, a)) |> Enum.max() end)}
    else
      _ -> :error
    end
  end

  defp added_box(_bundle, _patch), do: :error

  ## The record

  defp input(scene, record, m) do
    id = get_in(record, ["inputs", "object", "id"])

    cond do
      get_in(record, ["producer", "id"]) != m["id"] or m["id"] not in ~w(curve_split split) ->
        {:error, "The cut candidate wasn't made by #{m["id"]}."}

      match?(%Object{cut_connection: %{}}, is_binary(id) && Scene.get(scene, id)) ->
        {:error, "#{id} is a cut connector, which can't be cut again."}

      match?(%Object{role: "part"}, is_binary(id) && Scene.get(scene, id)) ->
        {:ok, Scene.get(scene, id)}

      true ->
        {:error, "The cut candidate's input #{inspect(id)} isn't a part of this scene."}
    end
  end

  # Each mesh output defines one reference, and the retained asset with that reference
  # holds the hash of its bytes. Duplicates refuse before any map is built, so two cuts
  # can't quietly share one name.
  defp definitions(record, assets) do
    rows = for %{"output" => %{"type" => "mesh"}} = row <- List.wrap(record["outputs"]), do: row
    refs = Enum.map(rows, & &1["ref"])

    cond do
      not Enum.any?(rows, &(&1["role"] == "model-piece")) ->
        {:error, "The cut candidate has no model pieces."}

      bad = Enum.find(rows, &(not definition?(&1))) ->
        {:error,
         "The cut candidate's output #{inspect(bad["ref"])} isn't a model piece or connector reference."}

      (dupes = refs -- Enum.uniq(refs)) != [] ->
        {:error, "The cut candidate defines #{Enum.join(Enum.uniq(dupes), ", ")} more than once."}

      true ->
        Enum.reduce_while(rows, {:ok, %{}}, fn row, {:ok, defs} ->
          case asset(assets, row) do
            {:ok, sha} ->
              {:cont, {:ok, Map.put(defs, row["ref"], definition(row, sha))}}

            :error ->
              {:halt, {:error, "The cut candidate retains no exact bytes for #{row["ref"]}."}}
          end
        end)
    end
  end

  defp definition?(%{"ref" => ref, "role" => role, "output" => %{"file" => file}})
       when is_binary(ref) and is_binary(file) do
    match?([_, _, ^role, _], Regex.run(@ref, ref))
  end

  defp definition?(_row), do: false

  defp definition(row, sha) do
    [_, cut, role, index] = Regex.run(@ref, row["ref"])

    %{
      ref: row["ref"],
      role: role,
      cut: String.to_integer(cut),
      index: String.to_integer(index),
      output: row["output"],
      sha256: sha
    }
  end

  defp asset(assets, %{"ref" => ref, "role" => role, "output" => %{"file" => file}}) do
    case Enum.filter(List.wrap(assets), &(&1["file"] == "outputs/" <> file)) do
      [%{"ref" => ^ref, "role" => ^role, "sha256" => sha}] when is_binary(sha) ->
        if sha =~ @sha, do: {:ok, sha}, else: :error

      _ ->
        :error
    end
  end

  # A typed connector's profile is the one the bundle retains.
  defp family(record, assets) do
    joint = get_in(record, ["effective", "params", "joint"])
    data = get_in(record, ["result", "data", "connector_development"])

    profile =
      Enum.find(
        List.wrap(assets),
        &(&1["file"] == "profile/selected.json" and &1["role"] == "profile")
      )

    cond do
      joint not in @typed ->
        {:ok, joint}

      is_map(data) and is_map(profile) and data["joint"] == joint and is_binary(data["profile"]) and
        is_binary(data["profile_revision"]) and data["profile_sha256"] == profile["sha256"] ->
        {:ok, joint}

      true ->
        {:error, "The cut candidate's #{joint} profile doesn't match the one it retains."}
    end
  end

  @doc "Advisory warning when a Snap or Press connector is applied while still in development."
  @spec development_warnings(map()) :: [String.t()]
  def development_warnings(record) when is_map(record) do
    joint = get_in(record, ["effective", "params", "joint"])

    if joint in @typed and not released?(record) do
      [
        "#{String.capitalize(to_string(joint))} connectors are still in development: geometry is checked, but printing and repair are not yet qualified."
      ]
    else
      []
    end
  end

  def development_warnings(_), do: []

  defp released?(record),
    do: get_in(record, ["result", "data", "connector_development", "production_apply"]) == true

  defp development(record) do
    joint = get_in(record, ["effective", "params", "joint"])

    "#{String.capitalize(to_string(joint))} connectors are still in development: their " <>
      "geometry is checked, but printing and repair aren't qualified, so Clay doesn't apply one yet."
  end

  # Uses: each connection's hosts and connector, and its relations' ends and flex body.
  defp connections(record, defs, family) do
    rows = List.wrap(record["connections"])
    connectors = for {ref, %{role: "connector"}} <- defs, do: ref
    used = for %{"connector" => ref} <- rows, ref, do: ref

    cond do
      rows
      |> Enum.with_index()
      |> Enum.any?(fn {row, i} -> not is_map(row) or row["index"] != i end) ->
        {:error, "The cut candidate's connections are out of order."}

      problem = Enum.find_value(rows, &connection_error(&1, defs, family)) ->
        {:error, "The cut candidate's connection #{problem}"}

      Enum.sort(used) != Enum.sort(connectors) ->
        {:error, "Every connector of the cut must belong to exactly one connection."}

      true ->
        {:ok, rows}
    end
  end

  defp connection_error(%{"index" => i, "hosts" => [_ | _] = hosts} = row, defs, family) do
    connector = row["connector"]
    relations = row["relations"]

    cond do
      Enum.uniq(hosts) != hosts or
          Enum.any?(hosts, &(not match?(%{role: "model-piece"}, defs[&1]))) ->
        "#{i} names a host that isn't one model piece of the cut."

      not is_nil(connector) and not match?(%{role: "connector"}, defs[connector]) ->
        "#{i} names a connector #{inspect(connector)} the cut doesn't define."

      not is_list(relations) ->
        "#{i} has no relations list."

      family not in @typed and (connector != nil or relations != []) ->
        "#{i} relates a connector, but a #{family} cut has none."

      family in @typed and is_nil(connector) ->
        "#{i} has no #{family} connector."

      not Enum.all?(relations, &relation?(&1, connector, hosts, family)) ->
        "#{i} has a relation that isn't a #{family} between its connector and a host."

      family == "snap" and Enum.map(relations, & &1["b"]) != hosts ->
        "#{i} needs one latch per host."

      true ->
        nil
    end
  end

  defp connection_error(%{"index" => i}, _defs, _family), do: "#{i} has no hosts."

  defp relation?(%{"type" => type, "a" => a, "b" => b} = r, connector, hosts, family) do
    type == family and a == connector and b in hosts and
      case r["flex"] do
        %{"body" => ^connector} = flex -> family != "snap" or flex["repeat"] == false
        nil -> family != "snap"
        _ -> false
      end
  end

  defp relation?(_relation, _connector, _hosts, _family), do: false

  defp selected(record, defs) do
    case record["selected_half"] do
      %{"status" => "captured", "ref" => ref} ->
        if match?(%{role: "model-piece"}, defs[ref]),
          do: {:ok, ref},
          else: {:error, "The cut candidate's selected half isn't one of its model pieces."}

      %{"status" => "not_applicable"} ->
        {:ok, nil}

      _ ->
        {:error, "The cut candidate doesn't say which half is selected."}
    end
  end

  ## Ids, then objects, then relations

  # Model piece 0 keeps the input's id. The others take Place's defaults, numbered in
  # the cut's order across every cut, then the connectors in connection order.
  defp allocate(scene, input, defs, connections) do
    [{first, 1} | rest] = pieces(defs)
    taken = MapSet.new(scene.objects, & &1.id)

    {ids, taken} =
      Enum.reduce(rest, {%{first.ref => input.id}, taken}, fn {d, k}, {ids, taken} ->
        id = Place.unique_in(taken, d.output["id"] || "#{input.id}_#{k}")
        {Map.put(ids, d.ref, id), MapSet.put(taken, id)}
      end)

    {ids, _taken} =
      for(%{"connector" => ref, "index" => i} <- connections, ref, do: {ref, i})
      |> Enum.reduce({ids, taken}, fn {ref, i}, {ids, taken} ->
        id = Place.unique_in(taken, defs[ref].output["id"] || "#{input.id}_key_#{i + 1}")
        {Map.put(ids, ref, id), MapSet.put(taken, id)}
      end)

    ids
  end

  # Model pieces in the cut's order, numbered from 1 as Place's `@piece_k`.
  defp pieces(defs) do
    defs
    |> Map.values()
    |> Enum.filter(&(&1.role == "model-piece"))
    |> Enum.sort_by(&{&1.cut, &1.index})
    |> Enum.with_index(1)
  end

  defp build(scene, input, src, defs, connections, ids, ctx) do
    [{first, 1} | rest] = pieces(defs)
    material = (input.print || %{})["material"]

    piece_0 = %{
      input
      | name: first.output["label"] || input.name,
        color: first.output["color"] || input.color,
        source: Place.mesh_source(ctx.run, first.output["file"]),
        derived: derived(ctx, first, src),
        print: print(input.print, first.output)
    }

    pieces =
      for {d, k} <- rest do
        Object.with_defaults(%Object{
          id: ids[d.ref],
          name: d.output["label"] || "#{input.name}, piece #{k}",
          role: "part",
          source: Place.mesh_source(ctx.run, d.output["file"]),
          derived: derived(ctx, d, src),
          parent: input.id,
          transform: @identity,
          color: d.output["color"] || input.color,
          print: print(%{"material" => material}, d.output)
        })
      end

    scene = replace(scene, piece_0)
    scene = %{scene | objects: scene.objects ++ pieces}

    scene =
      for %{"connector" => ref, "index" => i} = row <- connections, ref, reduce: scene do
        scene ->
          d = defs[ref]

          key =
            Object.with_defaults(%Object{
              id: ids[ref],
              name: d.output["label"] || "#{input.name}, key #{i + 1}",
              role: "part",
              source: Place.mesh_source(ctx.run, d.output["file"]),
              derived: derived(ctx, d, src),
              parent: input.id,
              transform: @identity,
              color: d.output["color"] || Place.next_part_color(scene),
              print: print(%{"material" => material, "spares" => 1}, d.output),
              cut_connection: connection(row, d, defs, ids, ctx)
            })

          %{scene | objects: scene.objects ++ [key]}
      end

    added = Enum.map(pieces, & &1.id) ++ for(%{"connector" => r} <- connections, r, do: ids[r])
    aliases = for {d, k} <- rest, into: %{}, do: {"@piece_#{k}", ids[d.ref]}

    # What Remove gives piece 0 back, while it still has what staging gave it.
    restore =
      for {field, old, new} <- [
            {"name", input.name, piece_0.name},
            {"color", input.color, piece_0.color},
            {"print", input.print, piece_0.print}
          ],
          old != new,
          into: %{},
          do: {field, %{"from" => new, "to" => old}}

    {scene,
     Place.placed("derive", input.id, %{
       "source" => src,
       "added" => added,
       "aliases" => aliases,
       "restore" => restore,
       "cut_role" => input.derived && input.derived["cut_role"]
     })}
  end

  defp replace(scene, %Object{id: id} = o),
    do: %{scene | objects: Enum.map(scene.objects, &if(&1.id == id, do: o, else: &1))}

  defp derived(ctx, d, src),
    do: %{
      "from" => src,
      "plugin" => ctx.m["id"],
      "run" => ctx.run,
      "output" => d.output["name"],
      "cut_role" => d.role
    }

  # The output's own valid print fields win; `base` fills only what they leave out.
  defp print(base, output) do
    (base || %{})
    |> Map.merge(Map.take(output["print"] || %{}, @print))
    |> Place.merge_extras(output["extras"])
    |> Map.reject(fn {_k, v} -> is_nil(v) end)
    |> then(&if(&1 == %{}, do: nil, else: &1))
  end

  defp connection(row, d, defs, ids, ctx) do
    hosts = for ref <- row["hosts"], do: %{"id" => ids[ref], "sha256" => defs[ref].sha256}
    data = ctx.bundle["record"]["result"]["data"]["connector_development"]

    %{
      "candidate" => %{
        "id" => ctx.bundle["id"],
        "manifest_sha256" => ctx.bundle["manifest_sha256"]
      },
      "run" => ctx.run,
      "connection" => row["index"],
      "hosts" => hosts,
      "connector_sha256" => d.sha256,
      "pair_sha256" => Object.pair_sha256(d.sha256, Enum.map(hosts, & &1["sha256"])),
      "profile" => %{
        "status" => "development",
        "family" => data["profile"],
        "revision" => data["profile_revision"],
        "sha256" => data["profile_sha256"]
      },
      "process" => %{"status" => "unavailable", "reason" => "no qualified process row exists"},
      "orientations" => %{
        "status" => "unavailable",
        "reason" => "no qualified orientation row exists"
      },
      "references" => %{"check" => "#{Runs.rel(ctx.run)}/run.json", "repair" => nil}
    }
  end

  # A typed connection's relations resolve only their ends and flex body. A Snap or
  # Press candidate's Glue placement evidence never becomes a joint. Other joint
  # choices keep it as Place's ordinary additions.
  defp relate({scene, placed}, _record, connections, family, ids, _input)
       when family in @typed do
    {joints, new} =
      for %{"relations" => relations} <- connections,
          r <- relations,
          reduce: {scene.joints, []} do
        {joints, new} ->
          a = ids[r["a"]]
          b = ids[r["b"]]
          id = Place.unique_in(MapSet.new(joints, & &1["id"]), "#{a}_to_#{b}")

          joint =
            r
            |> Map.merge(%{"id" => id, "a" => a, "b" => b})
            |> then(&if(&1["flex"], do: put_in(&1, ["flex", "body"], a), else: &1))

          {joints ++ [joint], new ++ [id]}
      end

    {:ok, %{scene | joints: joints}, %{placed | "joints" => new}}
  end

  defp relate({scene, placed}, record, _connections, _family, _ids, input),
    do:
      Place.additions(
        scene,
        record["geometry"]["placement_evidence"],
        placed,
        %{input: %{"id" => input.id}}
      )

  defp validate(scene) do
    case Scene.validate(scene) do
      :ok -> :ok
      {:error, msg} -> {:error, "The staged cut doesn't fit the scene: #{msg}"}
    end
  end
end
