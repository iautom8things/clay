defmodule Clay.Eval.Geometry do
  @moduledoc """
  The measurements behind the `held` and `trace_truth` checks (docs/EVAL.md),
  which Clay's MCP tools don't make: `priv/eval/geometry.py` measures the
  last render's STLs, placed by the manifest's world matrices, with clay-py's
  own mesh code.
  """

  alias Clay.{Assembly, Project}

  @doc """
  For each `{part, fixture}` pair: `"in_hull"` and `"in_box"`, the share of
  the fixture's volume inside the part's convex hull and its box, and
  `"proud_mm"`, how far the fixture's top stands above the part's top, at
  rest. A pair missing from the manifest is left out. `:cmd` overrides the command runner,
  which defaults to `Clay.Process.cmd/3`.
  """
  @spec held(Project.t(), map(), [{String.t(), String.t()}], keyword()) ::
          {:ok, [map()]} | {:error, String.t()}
  def held(%Project{} = project, manifest, pairs, opts \\ []) do
    placed = Map.new(manifest["objects"] || [], &{&1["id"], &1["matrix"]})

    rows =
      for {part, fixture} <- pairs,
          is_list(placed[part]) and is_list(placed[fixture]),
          do: %{
            part: part,
            part_stl: Assembly.stl_path(project, part),
            part_matrix: placed[part],
            fixture: fixture,
            fixture_stl: Assembly.stl_path(project, fixture),
            fixture_matrix: placed[fixture]
          }

    if rows == [],
      do: {:ok, []},
      else: with({:ok, out} <- measure(%{held: rows}, opts), do: {:ok, out["held"]})
  end

  @doc """
  Each true tool (`"name"`, `"polygon"` rings, `"thickness"`) against the
  traced fixture that overlaps it most: `traced` is `[%{fixture:, stl:,
  centroid:, clearance:}]`. A row has `"fixture"` nil when none overlaps
  half the tool, else `"tight"`, `"play"`, `"slide"` and `"fixture_thickness"`.
  """
  @spec truth([map()], [map()]) :: {:ok, [map()]} | {:error, String.t()}
  def truth(tools, traced) do
    with {:ok, out} <- measure(%{truth: tools, traced: traced}, []), do: {:ok, out["truth"]}
  end

  defp measure(spec, opts) do
    path =
      Path.join(
        System.tmp_dir!(),
        "clay_eval_geometry_#{System.unique_integer([:positive])}.json"
      )

    File.write!(path, Jason.encode!(spec))

    try do
      uv = System.find_executable("uv") || Path.expand("~/.local/bin/uv")
      py = Application.fetch_env!(:clay, :py_project)
      script = Application.app_dir(:clay, "priv/eval/geometry.py")
      argv = ["run", "--quiet", "--project", py, "python", script, path]
      cmd = Keyword.get(opts, :cmd, &Clay.Process.cmd/3)
      {out, status} = cmd.(uv, argv, stderr_to_stdout: true)
      lines = String.split(out, "\n", trim: true)

      case status == 0 && Jason.decode(List.last(lines) || "") do
        {:ok, %{} = result} ->
          {:ok, result}

        _ ->
          {:error,
           "geometry.py failed (exit #{status}): #{lines |> Enum.take(-3) |> Enum.join(" / ")}"}
      end
    after
      File.rm(path)
    end
  end
end
