defmodule Clay.Plugins.Check do
  @moduledoc """
  The host's checks on what a plugin returned (docs/PLUGINS.md 3.4, 4.3):
  the result names files that exist, of the types the manifest declares, and
  every mesh passes the gate measured by `clay-py plugin-check`: it reads,
  has triangles within the limit, a sane box, stays near the input for a
  transform or a split, and is closed and manifold when it becomes a part.
  """

  alias Clay.{Cli, Projects}
  alias Clay.Plugins.{Manifest, Runs}

  @min_side 0.1
  @max_side 2000

  @doc """
  Checks `result` from plugin `m` with outputs in `out_dir`. `input` is the
  request's first object input (nil for generate). Returns
  `{:ok, %{file => numbers}, warnings}` or `{:error, reason}`, where the
  reason ends "Nothing changed."

  `opts[:connectors]` maps a cut connector's output file to the addition its
  owner accepted, `%{"sha256", "input_sha256", "min", "max"}`, which only
  `Clay.CutConnections.allowance/4` builds. In a run on that input, that file
  may reach past the input's box into the addition when its bytes have that
  hash; a plan never may. With `findings: true` a growth refusal is
  `{:error, reason, finding}`, with what was measured.
  """
  @spec check(map(), map(), Path.t(), map() | nil, keyword()) ::
          {:ok, %{String.t() => map()}, [String.t()]}
          | {:error, String.t()}
          | {:error, String.t(), map()}
  def check(m, result, out_dir, input, opts \\ []) do
    outputs = result["outputs"] || []
    mode = opts[:mode] || "run"
    accepted = if mode == "run", do: opts[:connectors] || %{}, else: %{}

    with :ok <- shape(m, result, out_dir, mode, opts[:project] || out_dir) do
      meshes = for %{"type" => "mesh"} = o <- outputs, do: o

      case meshes do
        [] ->
          {:ok, %{}, []}

        _ ->
          with {:ok, measured} <- measure(Enum.map(meshes, &Path.join(out_dir, &1["file"]))) do
            allowed = &accepted?(accepted[&1], &1, &2, &3, input, out_dir)
            gate(m, meshes, measured, input, mode, allowed)
          end
      end
    end
    |> case do
      {:error, reason} ->
        {:error, rejected(m, reason)}

      {:error, reason, finding} ->
        if opts[:findings],
          do: {:error, rejected(m, reason), finding},
          else: {:error, rejected(m, reason)}

      ok ->
        ok
    end
  end

  defp rejected(m, reason), do: "#{m["id"]}'s output was rejected: #{reason}. Nothing changed."

  # The result's own shape: plain file names that exist, types the manifest
  # declares, and the outputs a kind needs.
  defp shape(m, result, out_dir, mode, root) do
    outputs = result["outputs"] || []
    declared = Map.new(m["outputs"] || [], &{&1["name"], &1["type"]})

    problems =
      [
        unless(is_binary(result["summary"]) and String.trim(result["summary"]) != "",
          do: "the result has no summary"
        ),
        unless(is_list(outputs), do: "outputs must be a list"),
        for o <- List.wrap(outputs) do
          case o do
            %{"name" => name, "type" => type, "file" => file} when is_binary(file) ->
              cond do
                Map.get(declared, name) != type ->
                  "#{file} is output #{inspect(name)} of type #{type}, which the manifest doesn't declare"

                Path.basename(file) != file or String.starts_with?(file, ".") ->
                  "#{file} must be a plain file name in out_dir"

                not output_file?(root, out_dir, file) ->
                  "#{file} isn't in out_dir"

                true ->
                  nil
              end

            _ ->
              ~s(every output needs {"name", "type", "file"})
          end
        end,
        kind_problem(m["kind"], outputs, mode)
      ]
      |> List.flatten()
      |> Enum.reject(&is_nil/1)

    case problems do
      [] -> :ok
      [first | _] -> {:error, first}
    end
  end

  defp output_file?(root, out_dir, file) do
    with {:ok, path} <- Projects.safe_path(root, Path.join(out_dir, file)) do
      File.regular?(path)
    else
      _ -> false
    end
  end

  defp kind_problem("transform", outputs, "run") do
    # None means there was nothing to do (repair on a closed mesh).
    case Enum.count(List.wrap(outputs), &match?(%{"type" => "mesh"}, &1)) do
      n when n in [0, 1] -> nil
      n -> "a transform returns one mesh, or none when there is nothing to do; this returned #{n}"
    end
  end

  defp kind_problem("split", outputs, "run") do
    if Enum.count(List.wrap(outputs), &match?(%{"type" => "mesh"}, &1)) < 1,
      do: "a split returns its pieces as meshes, this returned none"
  end

  defp kind_problem(_kind, _outputs, _mode), do: nil

  @doc "Runs `clay-py plugin-check` on `paths`. `{:ok, [numbers]}` in order."
  @spec measure([Path.t()]) :: {:ok, [map()]} | {:error, String.t()}
  def measure(paths) do
    args = ["plugin-check" | Enum.flat_map(paths, &["--stl", &1])]

    case Cli.py(args, timeout: to_timeout(minute: 10)) do
      {:ok, %{"meshes" => meshes}} -> {:ok, meshes}
      {:ok, _} -> {:error, "the mesh check returned nothing"}
      {:error, msg} -> {:error, "the mesh check failed: #{msg}"}
    end
  end

  defp gate(m, meshes, measured, input, mode, allowed) do
    cap = min(m["limits"]["max_triangles"], Manifest.triangle_cap())
    growth = m["limits"]["max_growth_mm"]

    meshes
    |> Enum.zip(measured)
    |> Enum.reduce_while({:ok, %{}, []}, fn {out, n}, {:ok, acc, warnings} ->
      file = out["file"]
      role = role(m, out, input)
      over = if is_nil(n["error"]) and is_map(n["bbox"]), do: outgrown(m, n, input, growth)
      accepted = over != nil and allowed.(file, n, growth)

      problem =
        cond do
          n["error"] ->
            "#{file}: #{n["error"]}"

          n["triangles"] < 1 ->
            "#{file} has no triangles"

          n["triangles"] > cap ->
            "#{file} has #{count(n["triangles"])} triangles, more than #{count(cap)}"

          n["finite"] == false ->
            "#{file} has coordinates that aren't numbers"

          bad_size?(n["bbox"]["size"]) ->
            "#{file} is #{size(n["bbox"]["size"])} mm; every side must be 0.1 to 2,000 mm"

          over != nil and not accepted ->
            {"#{file} reaches #{mm(over)} past #{input["id"]}'s box (#{growth} mm allowed)",
             %{
               "code" => "source_growth",
               "file" => file,
               "reach_mm" => Float.round(over, 3),
               "allowed_mm" => growth
             }}

          role == "part" and mode == "run" and not n["closed"] ->
            "#{file} isn't closed (#{count(n["open_edges"])} open edges)"

          role == "part" and mode == "run" and not n["manifold"] ->
            "#{file} isn't manifold"

          true ->
            nil
        end

      case problem do
        {text, finding} ->
          {:halt, {:error, text, finding}}

        text when is_binary(text) ->
          {:halt, {:error, text}}

        nil ->
          name = out["id"] || out["label"] || Path.rootname(file)

          more =
            [
              if(accepted,
                do:
                  "#{file} reaches #{mm(over)} past #{input["id"]}'s box, inside the addition its owner accepted"
              ),
              if(role != "part" and not n["closed"],
                do:
                  "#{file} isn't closed (#{count(n["open_edges"])} open edges); fine for a #{role}"
              ),
              if(role == "part" and (n["components"] || 1) > 1,
                do: "#{name} has #{n["components"]} separate bodies"
              )
            ]
            |> Enum.reject(&is_nil/1)

          {:cont, {:ok, Map.put(acc, file, Map.delete(n, "path")), warnings ++ more}}
      end
    end)
    |> case do
      {:ok, numbers, warnings} ->
        {:ok, Map.new(numbers, fn {f, n} -> {f, Map.put(n, "file", "out/#{f}")} end), warnings}

      error ->
        error
    end
  end

  # A cut connector may reach into the addition its owner accepted for this input: with
  # its exact bytes, every side inside the input's box grown by the allowance or the
  # addition's.
  defp accepted?(
         %{"sha256" => sha, "input_sha256" => from, "min" => lo, "max" => hi},
         file,
         n,
         growth,
         %{"sha256" => from} = input,
         out_dir
       )
       when is_binary(sha) and is_binary(from) and is_list(lo) and is_list(hi) do
    %{"min" => in_lo, "max" => in_hi} = input["bbox"]
    box_lo = Enum.zip_with([in_lo, lo], fn [a, b] -> min(a - growth, b) - 1.0e-3 end)
    box_hi = Enum.zip_with([in_hi, hi], fn [a, b] -> max(a + growth, b) + 1.0e-3 end)

    Enum.all?(Enum.zip(n["bbox"]["min"], box_lo), fn {a, b} -> a >= b end) and
      Enum.all?(Enum.zip(n["bbox"]["max"], box_hi), fn {a, b} -> a <= b end) and
      Runs.sha256(Path.join(out_dir, file)) == sha
  end

  defp accepted?(_addition, _file, _n, _growth, _input, _out_dir), do: false

  defp role(%{"kind" => kind}, _out, input) when kind in ~w(transform split),
    do: (input && input["role"]) || "part"

  defp role(_m, out, _input), do: out["role"] || "part"

  defp bad_size?(size),
    do: Enum.any?(size, &(not is_number(&1) or &1 < @min_side or &1 > @max_side))

  # How far in mm the output's box reaches past the input's box grown by the
  # allowance, or nil when it fits.
  defp outgrown(%{"kind" => kind}, n, %{"bbox" => %{"min" => lo, "max" => hi}}, growth)
       when kind in ~w(transform split) do
    over =
      Enum.zip_with([n["bbox"]["min"], lo], fn [a, b] -> b - growth - a end) ++
        Enum.zip_with([n["bbox"]["max"], hi], fn [a, b] -> a - (b + growth) end)

    worst = Enum.max(over)
    if worst > 1.0e-3, do: worst * 1.0
  end

  defp outgrown(_m, _n, _input, _growth), do: nil

  defp mm(x), do: "#{Float.round(x, 1)} mm"

  defp size(s), do: Enum.map_join(s, " x ", &num/1)

  defp num(x) when is_float(x), do: x |> Float.round(1) |> :erlang.float_to_binary([:short])
  defp num(x), do: to_string(x)

  @doc "A whole number with thousands separators: 812,440."
  def count(nil), do: "?"

  def count(n) when is_integer(n) do
    n
    |> Integer.to_string()
    |> String.reverse()
    |> String.replace(~r/(\d{3})(?=\d)/, "\\1,")
    |> String.reverse()
  end

  def count(n), do: to_string(n)
end
