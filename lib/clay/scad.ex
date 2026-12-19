defmodule Clay.Scad do
  @moduledoc """
  OpenSCAD customizer parameters and rendering.

  Parameters are top-level assignments before the first module, function, or
  `/* [Hidden] */` section, following OpenSCAD's customizer conventions:

      /* [Size] */
      // Wall thickness
      wall = 2.4; // [0.8:0.2:6]
  """

  alias Clay.Scad.Param

  # The value reads string literals whole, so a `;` or `//` inside one ends nothing.
  @assign ~r/^\s*([A-Za-z_][A-Za-z0-9_]*)\s*=\s*((?:"(?:[^"\\]|\\.)*"|[^";])+?)\s*;\s*(?:\/\/\s*(.*))?$/

  def params(source) do
    source
    |> String.split("\n")
    |> Enum.with_index()
    |> Enum.reduce_while({nil, nil, []}, &param_line/2)
    |> elem(2)
    |> Enum.reverse()
  end

  defp param_line({line, idx}, {group, desc, acc}) do
    trimmed = String.trim(line)

    cond do
      Regex.match?(~r/^\/\*\s*\[\s*Hidden\s*\]\s*\*\//i, trimmed) ->
        {:halt, {group, nil, acc}}

      Regex.match?(~r/^(module|function)\s/, trimmed) ->
        {:halt, {group, nil, acc}}

      match = Regex.run(~r/^\/\*\s*\[(.+?)\]\s*\*\/$/, trimmed) ->
        {:cont, {Enum.at(match, 1), nil, acc}}

      match = Regex.run(~r/^\/\/\s*(.+)$/, trimmed) ->
        {:cont, {group, Enum.at(match, 1), acc}}

      match = Regex.run(@assign, line) ->
        [_, name | rest] = match
        [raw, hint] = Enum.take(rest ++ [nil], 2)

        case parse_param(name, String.trim(raw), hint, group, desc, idx) do
          nil -> {:cont, {group, nil, acc}}
          param -> {:cont, {group, nil, [param | acc]}}
        end

      true ->
        {:cont, {group, nil, acc}}
    end
  end

  defp parse_param("$" <> _, _, _, _, _, _), do: nil

  defp parse_param(name, raw, hint, group, desc, idx) do
    base = %Param{name: name, group: group, description: desc, line: idx}

    case literal(raw) do
      {:ok, value} when is_number(value) ->
        struct(%{base | value: value, type: :number}, number_hint(hint, value))

      {:ok, value} when is_boolean(value) ->
        %{base | value: value, type: :bool}

      {:ok, value} when is_binary(value) ->
        %{base | value: value, type: :string, options: list_hint(hint)}

      _ ->
        nil
    end
  end

  defp literal("true"), do: {:ok, true}
  defp literal("false"), do: {:ok, false}
  defp literal("\"" <> _ = raw), do: Jason.decode(raw)

  defp literal(raw) do
    case Float.parse(raw) do
      {f, ""} -> {:ok, if(String.contains?(raw, [".", "e", "E"]), do: f, else: trunc(f))}
      _ -> :error
    end
  end

  defp number_hint(nil, value), do: default_range(value)

  defp number_hint(hint, value) do
    with [_, inner] <- Regex.run(~r/^\[([^\]]+)\]/, String.trim(hint)),
         nums <- String.split(inner, ":"),
         parsed <- Enum.map(nums, &Float.parse/1),
         true <- Enum.all?(parsed, &match?({_, ""}, &1)) do
      case Enum.map(parsed, &elem(&1, 0)) do
        [max] -> %{min: 0, max: max, step: step_for(value)}
        [min, max] -> %{min: min, max: max, step: step_for(value)}
        [min, step, max] -> %{min: min, max: max, step: step}
        _ -> default_range(value)
      end
    else
      _ -> Map.put(default_range(value), :options, list_hint(hint))
    end
  end

  defp default_range(value) do
    span = max(abs(value) * 2, 10)
    %{min: if(value < 0, do: -span, else: 0), max: span, step: step_for(value)}
  end

  defp step_for(value) when is_integer(value), do: 1
  defp step_for(_), do: 0.1

  defp list_hint(nil), do: nil

  defp list_hint(hint) do
    case Regex.run(~r/^\[([^\]]+)\]/, String.trim(hint)) do
      [_, inner] ->
        inner |> String.split(",") |> Enum.map(&(&1 |> String.trim() |> unquote_str()))

      _ ->
        nil
    end
  end

  defp unquote_str(s), do: s |> String.trim("\"") |> String.split(":") |> hd()

  @doc "Rewrites one parameter's default value in the source, keeping its hint comment."
  def set_param(source, name, value) do
    lines = String.split(source, "\n")

    case Enum.find(params(source), &(&1.name == name)) do
      nil ->
        {:error, "no parameter named #{name}"}

      %Param{line: idx} ->
        line = Enum.at(lines, idx)
        [_, _, {start, len} | _] = Regex.run(@assign, line, return: :index)
        tail = binary_part(line, start + len, byte_size(line) - start - len)
        new = binary_part(line, 0, start) <> format(value) <> tail
        {:ok, lines |> List.replace_at(idx, new) |> Enum.join("\n")}
    end
  end

  @holds ~r/^(\s*holds\s*=\s*)[^;]*;/m

  @doc "Rewrites a template's `holds = [...]` list, or `:error` when the source has none."
  def set_holds(source, holds) do
    if Regex.match?(@holds, source) do
      list = format(holds)
      {:ok, Regex.replace(@holds, source, fn _, lead -> lead <> list <> ";" end, global: false)}
    else
      :error
    end
  end

  @doc """
  An OpenSCAD literal for a JSON value: numbers, booleans, strings, lists,
  `nil` as `undef`. `{:raw, text}` is already a literal.
  """
  def format({:raw, text}), do: text
  def format(v) when is_binary(v), do: Jason.encode!(v)
  def format(v) when is_boolean(v), do: to_string(v)
  def format(nil), do: "undef"
  def format(v) when is_integer(v), do: Integer.to_string(v)
  def format(v) when is_list(v), do: "[" <> Enum.map_join(v, ", ", &format/1) <> "]"

  def format(v) when is_float(v) do
    if v == Float.round(v),
      do: :erlang.float_to_binary(v, decimals: 1),
      else: Float.to_string(Float.round(v, 4))
  end

  @doc """
  Renders `file` to a binary STL at `out`. `opts[:defines]` become `-D`
  overrides; relative paths resolve against `opts[:cd]` (default: the file's
  directory).
  The absolute timeout is 120 seconds; `opts[:timeout]` overrides it in milliseconds.
  Returns `{:ok, %{stl:, stats:, echo:, warnings:}}` or `{:error, log}`.
  """
  def render_file(file, out, opts \\ []) do
    dir = opts[:cd] || Path.dirname(file)
    file = Path.expand(file, dir)
    out = Path.expand(out, dir)
    File.mkdir_p!(Path.dirname(out))
    tmp = "#{out}.#{System.unique_integer([:positive])}.tmp.stl"

    args =
      ["--backend=manifold", "--export-format=binstl", "-o", tmp] ++
        define_args(opts[:defines]) ++ [file]

    {log, status} = run(args, opts)

    if status == 0 and File.exists?(tmp) do
      File.rename!(tmp, out)

      {:ok,
       %{
         stl: out,
         stats: stats(log),
         echo: grep(log, ~r/^ECHO: /),
         warnings: grep(log, ~r/^(WARNING|DEPRECATED)/)
       }}
    else
      File.rm(tmp)
      {:error, clean_log(log)}
    end
  end

  @doc """
  Renders `file`'s 2D geometry to an SVG at `out`, as `render_file/3` does an
  STL. `{:ok, %{svg:, echo:, warnings:}}`, `{:error, {:empty, echo}}` when
  the top level draws no 2D shape (nothing, or something 3D), or
  `{:error, log}`.
  """
  def render_2d(file, out, opts \\ []) do
    dir = opts[:cd] || Path.dirname(file)
    file = Path.expand(file, dir)
    out = Path.expand(out, dir)
    File.mkdir_p!(Path.dirname(out))
    tmp = "#{out}.#{System.unique_integer([:positive])}.tmp.svg"

    args =
      ["--backend=manifold", "--export-format=svg", "-o", tmp] ++
        define_args(opts[:defines]) ++ [file]

    {log, status} = run(args, opts)

    cond do
      status == 0 and File.exists?(tmp) ->
        File.rename!(tmp, out)

        {:ok,
         %{
           svg: out,
           echo: grep(log, ~r/^ECHO: /),
           warnings: grep(log, ~r/^(WARNING|DEPRECATED)/)
         }}

      String.contains?(log, "Current top level object is not a 2D object") ->
        File.rm(tmp)
        {:error, {:empty, grep(log, ~r/^ECHO: /)}}

      true ->
        File.rm(tmp)
        {:error, clean_log(log)}
    end
  end

  @doc """
  Evaluates `file` without building any geometry, which takes a fraction of a
  render, and returns its ECHO lines. Takes the options of `render_file/3`.
  """
  def echo_file(file, opts \\ []) do
    file = Path.expand(file, opts[:cd] || Path.dirname(file))

    args =
      ["--backend=manifold", "--export-format=echo", "-o", "-"] ++
        define_args(opts[:defines]) ++ [file]

    case run(args, opts) do
      {log, 0} -> {:ok, grep(log, ~r/^ECHO: /)}
      {log, _} -> {:error, clean_log(log)}
    end
  end

  defp define_args(defines),
    do: Enum.flat_map(defines || [], fn {k, v} -> ["-D", "#{k}=#{format(v)}"] end)

  # Every path is absolute, so OpenSCAD runs from a directory that can't vanish.
  # Started inside a project that gets deleted mid-launch, it aborts reading its
  # working directory and macOS shows a crash dialog.
  defp run(args, opts) do
    opts =
      Keyword.merge(opts,
        cd: System.tmp_dir!(),
        timeout: opts[:timeout] || to_timeout(second: 120)
      )

    Clay.Process.cmd(Application.fetch_env!(:clay, :openscad), args, opts)
  end

  defp stats(log) do
    for [_, k, v] <- Regex.scan(~r/^\s*(Vertices|Facets|Volumes|Genus):\s+(\d+)/m, log),
        into: %{},
        do: {String.downcase(k), String.to_integer(v)}
  end

  defp grep(log, re), do: log |> String.split("\n") |> Enum.filter(&Regex.match?(re, &1))

  defp clean_log(log) do
    log
    |> String.split("\n")
    |> Enum.reject(&(&1 == "" or String.starts_with?(&1, ["Geometries in cache", "CGAL Cache"])))
    |> Enum.take(-40)
    |> Enum.join("\n")
  end
end
