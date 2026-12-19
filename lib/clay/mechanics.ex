defmodule Clay.Mechanics do
  @moduledoc """
  The mechanics check (docs/ASSEMBLY.md section 3): Clay tries to put the
  assembly together. It finds what holds each piece in every direction, at
  rest, with each moving joint half way and at its end, and with each
  removable piece taken away; sweeps moving joints over their travel; checks
  flexing beams against the material; and takes the assembly apart to find an
  order it goes together in.

  `check/2` renders, runs the fastener check (`Clay.Hardware.check/1`) and
  `clay-py mechanics`, draws the issues, writes `.clay/out/mechanics/report.json`
  and broadcasts `{:mechanics, report}` on the project's topic. A report is
  cached by its `input_hash`; `report/1` marks it stale when the scene, a
  rendered STL, the catalog or the check's code changed since.
  """

  require Logger

  alias Clay.{Assembly, Chat, Cli, Project, Scene}
  alias Clay.Mechanics.{Pictures, Spec}

  @timeout to_timeout(minute: 5)

  @doc "Where the last report lives."
  @spec report_path(Project.t()) :: Path.t()
  def report_path(%Project{} = project), do: Project.path(project, "out/mechanics/report.json")

  @doc "True when the scene has two or more printed parts, any hardware, or any joint."
  @spec applies?(Scene.t()) :: boolean()
  def applies?(%Scene{} = scene) do
    parts = Enum.count(scene.objects, &(&1.role == "part" and not Spec.test_print?(&1)))
    parts >= 2 or scene.joints != [] or Enum.any?(scene.objects, &(&1.role == "hardware"))
  end

  @doc """
  Runs the check and returns `{:ok, report}` in the shape of docs/ASSEMBLY.md
  3.5. Options:

    * `sequence`: also take it apart for an assembly order (default `true`)
    * `objects`: only probe the groups holding these ids; sweeps, flex and
      the sequence still cover everything
    * `force`: run even when the last report is current (default `false`)
  """
  @spec check(Project.t(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def check(%Project{} = project, opts \\ []) do
    context = Assembly.check_context(project)

    :global.trans({{__MODULE__, project.dir}, self()}, fn -> run(project, opts, context) end, [
      node()
    ])
  end

  defp run(project, opts, context) do
    with {:ok, _scene} <- Scene.read(project),
         :ok <- render(project),
         {:ok, scene} <- Scene.read(project) do
      anchors = Scene.cached_anchors(project)
      hash = Spec.input_hash(project, scene, anchors, opts)

      case opts[:force] != true && cached(project, hash) do
        %{} = report ->
          Assembly.emit_check(project, context, %{
            "kind" => "assembly",
            "replay_url" => report["replay_url"],
            :check => Clay.Workpad.assembly_check(report),
            :pictures => []
          })

          {:ok, Map.put(report, "cached", true)}

        # The render checked its folders, but a link can appear while it runs.
        _ ->
          with :ok <- Assembly.inside(project),
               do: fresh(project, scene, anchors, hash, opts, context)
      end
    end
  end

  defp render(project) do
    case Assembly.render(project, views: false) do
      {:ok, _} ->
        :ok

      {:error, failed} ->
        {:error,
         "fix the render first:\n" <>
           Enum.map_join(failed, "\n", fn {id, log} -> "#{id}: #{log}" end)}
    end
  end

  defp cached(project, hash) do
    case read(project) do
      %{"input_hash" => ^hash, "replay_url" => url} = report when is_binary(url) -> report
      _ -> nil
    end
  end

  defp fresh(project, scene, anchors, hash, opts, context) do
    if Spec.bodies(project, scene) == [] do
      {:error, "nothing to check: the scene has no rendered parts"}
    else
      started = System.monotonic_time(:millisecond)
      dir = Project.path(project, "out/mechanics")
      File.mkdir_p!(dir)
      Enum.each(Path.wildcard(Path.join(dir, "issue_*.png")), &File.rm/1)

      spec = Spec.build(project, scene, anchors, opts, fasteners(project))

      checked =
        Enum.map(spec["bodies"], fn body ->
          %{
            "id" => body["id"],
            "copies" => body["copies"],
            "h" =>
              File.read!(body["stl"])
              |> then(&:crypto.hash(:sha256, &1))
              |> Base.encode16(case: :lower)
          }
        end)

      spec_path = Path.join(dir, "spec.json")
      File.write!(spec_path, Jason.encode!(spec))

      with {:ok, done} <-
             Cli.py(["mechanics", "--spec", spec_path, "--out-dir", dir], timeout: @timeout) do
        drawn = System.monotonic_time(:millisecond)
        issues = Pictures.issues(project, scene, done["issues"] || [])

        replay_url =
          Assembly.publish_check(
            project,
            "assembly",
            %{
              "objects" => checked,
              "joints" => spec["joints"],
              "frames" => spec["frames"],
              "motion" => Assembly.replay_motion(scene, Enum.map(checked, & &1["id"])),
              "sequence" => done["sequence"],
              "diagnostics" =>
                Enum.map(
                  done["issues"] || [],
                  &Map.take(&1, ~w(code objects joint state where direction moved))
                ),
              "collision" => nil,
              "worst_t" => nil
            },
            Clay.Workpad.assembly_check(done),
            context
          )

        report =
          report(done, issues, hash, opts, started, drawn) |> Map.put("replay_url", replay_url)

        write(project, report)
        Chat.broadcast(Clay.Project.key(project), {:mechanics, report})
        {:ok, report}
      end
    end
  end

  defp fasteners(project) do
    case Clay.Hardware.check(project) do
      {:ok, result} ->
        result

      {:error, msg} ->
        Logger.warning("#{project.slug}: fastener check failed: #{msg}")
        %{"fasteners" => [], "issues" => [fastener_failed(msg)]}
    end
  end

  defp fastener_failed(msg) do
    %{
      "code" => "fastener_check_failed",
      "severity" => "warning",
      "objects" => [],
      "joint" => nil,
      "state" => nil,
      "message" => "The fastener check didn't run: #{msg}",
      "fix" => nil,
      "where" => nil,
      "direction" => nil,
      "moved" => nil,
      "image" => nil
    }
  end

  defp report(done, issues, hash, opts, started, drawn) do
    issues = Enum.map(issues, &Map.drop(&1, ~w(arrow hidden)))
    now = System.monotonic_time(:millisecond)

    counts =
      for s <- ~w(error warning info),
          into: %{},
          do: {s, Enum.count(issues, &(&1["severity"] == s))}

    %{
      "version" => 1,
      "at" => DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601(),
      "input_hash" => hash,
      "options" => Spec.normalize(opts),
      "summary" => done["summary"],
      "counts" => counts,
      "ground" => done["ground"],
      "groups" => done["groups"],
      "states" => done["states"],
      "bodies" => done["bodies"],
      "joints" => done["joints"],
      "issues" => issues,
      "sequence" => done["sequence"],
      "engagements" => done["engagements"] || [],
      "notes" => done["notes"] || [],
      "copies_stl" => done["copies_stl"] || %{},
      "timings" =>
        Map.merge(done["timings"] || %{}, %{
          "check_s" => done["elapsed_s"],
          "pictures_s" => Float.round((now - drawn) / 1000, 2),
          "total_s" => Float.round((now - started) / 1000, 2)
        })
    }
  end

  defp write(project, report) do
    path = report_path(project)
    tmp = "#{path}.#{System.unique_integer([:positive])}.tmp"
    File.write!(tmp, Jason.encode!(report, pretty: true))
    File.rename!(tmp, path)
  end

  defp read(project) do
    with {:ok, body} <- File.read(report_path(project)),
         {:ok, %{} = report} <- Jason.decode(body),
         do: report,
         else: (_ -> nil)
  end

  @doc """
  The last report, with `"stale": true` when its inputs changed since (the
  scene, a rendered STL, the catalog, the check's code), or nil when there is
  none. Doesn't render.
  """
  @spec report(Project.t()) :: map() | nil
  def report(%Project{} = project) do
    with %{} = report <- read(project),
         {:ok, scene} <- Scene.read(project) do
      opts = options(report["options"])
      hash = Spec.input_hash(project, scene, Scene.cached_anchors(project), opts)
      Map.put(report, "stale", hash != report["input_hash"])
    else
      _ -> nil
    end
  end

  @doc """
  The world boxes of the compliant features the last mechanics check measured
  on `id` (living hinge webs, fins, prongs: each flex row's `region_w`), in the
  object's own frame, turned by `rotate` when given (OpenSCAD's `rotate`, as a
  print orientation is). Printability leaves thin walls inside them out
  (docs/COMPLIANCE.md 10.5): they are thin by design. `[]` without a report.
  """
  @spec flex_boxes(Project.t(), String.t(), [number()] | nil) :: [[[float()]]]
  def flex_boxes(%Project{} = project, id, rotate \\ nil) do
    with %{"joints" => joints} <- read(project),
         {:ok, scene} <- Scene.read(project),
         %{} <- Scene.get(scene, id) do
      to_local =
        scene
        |> Scene.world_matrix(id, Scene.cached_anchors(project))
        |> Clay.Scene.Math.invert()

      turn = Clay.Scene.Math.from_transform(%{"rotate" => rotate || [0, 0, 0]})
      m = Clay.Scene.Math.multiply(turn, to_local)

      for %{"flex" => %{"body" => ^id, "region_w" => [[_, _, _] = lo, [_, _, _] = hi]}} <- joints do
        corners =
          for x <- [Enum.at(lo, 0), Enum.at(hi, 0)],
              y <- [Enum.at(lo, 1), Enum.at(hi, 1)],
              z <- [Enum.at(lo, 2), Enum.at(hi, 2)],
              do: Clay.Scene.Math.transform_point(m, [x, y, z])

        [
          Enum.map(0..2, fn k -> corners |> Enum.map(&Enum.at(&1, k)) |> Enum.min() end),
          Enum.map(0..2, fn k -> corners |> Enum.map(&Enum.at(&1, k)) |> Enum.max() end)
        ]
      end
    else
      _ -> []
    end
  end

  defp options(%{} = o), do: [sequence: o["sequence"] != false, objects: o["objects"]]
  defp options(_), do: []
end
