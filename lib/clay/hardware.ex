defmodule Clay.Hardware do
  @moduledoc """
  Real, bought hardware: screws, nuts, washers, heat-set inserts, magnets,
  bearings, pins and springs. The catalog is `priv/hardware/index.json`,
  written by `priv/hardware/build_index.py`; the contract is docs/ASSEMBLY.md,
  section 2.

  A hardware object in a scene (role `hardware`, source
  `{"type": "hardware", "item", "length", "params"}`) is shown in the model,
  carves its holes in the parts named in its `holes` (`clay_holes()`), is
  checked against them (`check/1`) and is counted in the BOM (`bom/1`).
  """

  alias Clay.Hardware.{Bom, Check, Holes}

  @index "priv/hardware/index.json"

  @doc "The catalog: `%{\"version\", \"materials\", \"practice\", \"items\"}`. Cached until the file changes."
  @spec catalog() :: map()
  def catalog do
    path = Application.app_dir(:clay, @index)
    mtime = File.stat(path, time: :posix) |> then(&if(elem(&1, 0) == :ok, do: elem(&1, 1).mtime))

    case :persistent_term.get(__MODULE__, nil) do
      {^mtime, catalog} ->
        catalog

      _ ->
        catalog = load(path)
        :persistent_term.put(__MODULE__, {mtime, catalog})
        catalog
    end
  end

  defp load(path) do
    with {:ok, json} <- File.read(path),
         {:ok, %{"items" => items} = catalog} <- Jason.decode(json) do
      Map.put(catalog, "by_id", Map.new(items, &{&1["id"], &1}))
    else
      _ -> %{"version" => 1, "materials" => %{}, "practice" => [], "items" => [], "by_id" => %{}}
    end
  end

  @doc "The catalog item `id`, or nil."
  @spec item(String.t()) :: map() | nil
  def item(id) when is_binary(id), do: catalog()["by_id"][id]
  def item(_), do: nil

  @doc "The catalog's materials by key (`pla`, `pla_matte`, `petg`, `abs`)."
  @spec materials() :: map()
  def materials, do: catalog()["materials"]

  @doc """
  Every problem with a hardware `source` map, as sentences: the item exists, a
  length is a stock length (required when the item has `lengths`), `params`
  only for parametric items and only names they take.
  """
  @spec source_errors(map()) :: [String.t()]
  def source_errors(%{} = source) do
    case item(source["item"]) do
      nil ->
        [
          "source.item #{inspect(source["item"])} isn't in the hardware catalog (hardware_catalog lists it)"
        ]

      item ->
        length_errors(item, source["length"]) ++ param_errors(item, source["params"])
    end
  end

  defp length_errors(%{"lengths" => [_ | _] = lengths} = item, length) do
    mms = Enum.map(lengths, & &1["mm"])

    cond do
      is_nil(length) ->
        ["#{item["id"]} needs source.length, one of #{Enum.join(Enum.map(mms, &fmt/1), ", ")} mm"]

      not is_number(length) ->
        ["source.length must be a number of mm"]

      Enum.any?(mms, &(abs(&1 - length) < 1.0e-6)) ->
        []

      true ->
        {below, above} = Enum.split_with(mms, &(&1 < length))
        near = Enum.reject([List.last(below), List.first(above)], &is_nil/1)

        [
          "#{item["size"]} x #{fmt(length)} isn't a stock length for #{item["id"]}: #{Enum.map_join(near, " or ", &fmt/1)}"
        ]
    end
  end

  defp length_errors(_item, nil), do: []

  defp length_errors(item, _length),
    do: ["#{item["id"]} has no stock lengths; leave source.length out"]

  defp param_errors(_item, nil), do: []

  defp param_errors(%{"params" => %{} = known} = item, %{} = params) do
    for {k, v} <- params, reduce: [] do
      acc ->
        cond do
          not Map.has_key?(known, k) ->
            acc ++
              [
                "#{item["id"]} doesn't take param #{k} (takes #{Enum.join(Map.keys(known), ", ")})"
              ]

          not (is_number(v) and v > 0) ->
            acc ++ ["source.params.#{k} must be a number > 0"]

          true ->
            acc
        end
    end
  end

  defp param_errors(_item, %{} = params) when map_size(params) == 0, do: []
  defp param_errors(item, %{}), do: ["#{item["id"]} takes no params"]
  defp param_errors(_item, _), do: ["source.params must be an object"]

  @doc "The item's length for `source`: its `length`, else the item's default, else nil."
  @spec length_mm(map()) :: number() | nil
  def length_mm(%{} = source) do
    source["length"] || (item(source["item"]) || %{})["length_default"]
  end

  @doc """
  The item's params with `source.params` laid over the defaults (parametric
  items), plus derived values (a spring's `solid_length` and `rate_n_mm`).
  """
  @spec params(map()) :: map()
  def params(%{} = source) do
    item = item(source["item"]) || %{}

    defaults =
      for {k, %{"default" => d}} <- Map.get(item, "params") || %{}, into: %{}, do: {k, d}

    p = Map.merge(defaults, source["params"] || %{})

    if item["kind"] == "spring", do: Map.merge(p, spring(p)), else: p
  end

  # k = G d^4 / (8 D^3 n), G = 79 GPa = 79000 N/mm^2; solid = wire * (coils + 2 closed ends).
  defp spring(%{"od" => od, "wire" => d, "coils" => n}) do
    mean = od - d

    %{
      "solid_length" => d * (n + 2),
      "rate_n_mm" => 79_000 * :math.pow(d, 4) / (8 * :math.pow(mean, 3) * n)
    }
  end

  defp spring(_), do: %{}

  @doc "The length's label (`\"12 mm\"`, `\"1-1/4 in\"`), or nil."
  @spec length_label(map() | nil, number() | nil) :: String.t() | nil
  def length_label(nil, _), do: nil
  def length_label(_item, nil), do: nil

  def length_label(item, mm) do
    case Enum.find(item["lengths"] || [], &(abs(&1["mm"] - mm) < 1.0e-6)) do
      %{"label" => label} -> label
      nil -> "#{fmt(mm)} mm"
    end
  end

  @doc "`\"M3 x 12 mm socket head cap screw\"`: the item's title with its length."
  @spec title(map()) :: String.t() | nil
  def title(%{} = source) do
    case item(source["item"]) do
      nil -> nil
      item -> titled(item, length_mm(source))
    end
  end

  defp titled(item, nil), do: item["title"]

  defp titled(%{"size" => size, "title" => title} = item, mm) when is_binary(size) do
    label = length_label(item, mm)

    cond do
      String.starts_with?(title, size <> " ") and String.ends_with?(size, " mm") ->
        "#{sized(size, label)} #{String.replace_prefix(title, size <> " ", "")}"

      String.starts_with?(title, size <> " ") ->
        "#{size} x #{label} #{String.replace_prefix(title, size <> " ", "")}"

      true ->
        "#{title}, #{label}"
    end
  end

  defp titled(item, mm), do: "#{item["title"]}, #{length_label(item, mm)}"

  @doc "Short label for the viewer: `\"8 × M3 x 12 SHCS\"`."
  @spec label(map(), pos_integer()) :: String.t()
  def label(%{} = source, count) do
    item = item(source["item"]) || %{"short" => source["item"]}
    short = item["short"] || item["title"] || source["item"]
    len = length_mm(source)

    body =
      case {item["size"], len} do
        {size, mm} when is_binary(size) and is_number(mm) ->
          "#{sized(size, length_label(item, mm))} #{String.replace_prefix(short, size <> " ", "")}"

        _ ->
          short
      end

    "#{count} × #{body}"
  end

  # "M3 x 12", "#8 x 1-1/4 in", and for a size in mm, "3 x 40 mm".
  defp sized(size, label) do
    case String.trim_trailing(size, " mm") do
      ^size -> "#{size} x #{String.replace_suffix(label, " mm", "")}"
      bare -> "#{bare} x #{label}"
    end
  end

  defdelegate shapes(item, feature, tolerance, tear), to: Holes
  defdelegate hole_rows(project, scene, anchors, part_id, drawn), to: Holes
  defdelegate hole_rows(scene, anchors, part_id, drawn \\ []), to: Holes
  defdelegate check(project, opts \\ []), to: Check
  defdelegate bom(project), to: Bom
  defdelegate bom_text(lines, title \\ nil), to: Bom, as: :text

  @doc false
  def fmt(n) when is_float(n) do
    if n == Float.round(n),
      do: Integer.to_string(trunc(n)),
      else: :erlang.float_to_binary(n, [:compact, decimals: 2])
  end

  def fmt(n), do: to_string(n)
end
