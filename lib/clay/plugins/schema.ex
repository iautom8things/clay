defmodule Clay.Plugins.Schema do
  @moduledoc """
  The JSON Schema subset plugin params use (docs/PLUGINS.md 2.4): `errors/2`
  checks a manifest's schema, `cast/3` checks a value against one, filling
  defaults and coercing numeric strings (Codex sends "0.6"). Both report every
  problem at once, each prefixed with its path: `params.depth: 12 is above
  the maximum 3 (mm)`.
  """

  @types ~w(number integer string boolean array object)
  @keys ~w(type description default minimum maximum enum pattern items minItems maxItems properties required x-unit x-clay)
  @units ~w(mm deg % mm/s px)
  @clay ~w(region color catalog printer)
  @color ~r/\A#[0-9a-fA-F]{6}\z/
  @sides ~w(top bottom front back left right sides)

  @doc "The x-unit values the subset knows."
  def units, do: @units

  ## The schema itself

  @doc """
  Problems with a params schema (`{"type": "object", "properties", "required"}`)
  as a list of messages; empty when it is fine. Every property needs a
  `description`, and a `default` unless it is required; defaults must
  validate against their property. Use `defaults: false` for stored extras,
  whose optional properties may be absent without inventing saved values.
  """
  @spec errors(term(), String.t(), keyword()) :: [String.t()]
  def errors(schema, path \\ "params", opts \\ [])

  def errors(%{} = schema, path, opts) do
    top =
      case Map.keys(schema) -- ~w(type properties required) do
        [] -> []
        extra -> ["#{path} doesn't take #{Enum.join(extra, ", ")} (type, properties, required)"]
      end

    if schema["type"] == "object",
      do: top ++ object_errors(schema, path, opts),
      else: top ++ [~s(#{path} must be {"type": "object", "properties": {...}})]
  end

  def errors(_schema, path, _opts),
    do: [~s(#{path} must be {"type": "object", "properties": {...}})]

  defp object_errors(schema, path, opts) do
    props = Map.get(schema, "properties", %{})
    required = Map.get(schema, "required", [])

    cond do
      not is_map(props) ->
        ["#{path}.properties must be an object"]

      not (is_list(required) and Enum.all?(required, &is_binary/1)) ->
        ["#{path}.required must be a list of property names"]

      true ->
        missing =
          for r <- required,
              not Map.has_key?(props, r),
              do: "#{path}.required names #{r}, which isn't a property"

        missing ++
          Enum.flat_map(Enum.sort(props), fn {name, prop} ->
            property_errors(prop, "#{path}.#{name}", name in required, opts)
          end)
    end
  end

  defp property_errors(%{} = prop, path, required?, opts) do
    own =
      [
        case Map.keys(prop) -- @keys do
          [] ->
            nil

          extra ->
            "#{path} uses #{Enum.join(extra, ", ")}, which Clay's schema subset doesn't know"
        end,
        unless(prop["type"] in @types,
          do: "#{path}.type must be one of #{Enum.join(@types, ", ")}"
        ),
        unless(is_binary(prop["description"]) and String.trim(prop["description"]) != "",
          do: "#{path} needs a description"
        ),
        unless(
          required? or Map.has_key?(prop, "default") or not Keyword.get(opts, :defaults, true),
          do: "#{path} needs a default (or list it in required)"
        ),
        unless(is_nil(prop["x-unit"]) or prop["x-unit"] in @units,
          do: "#{path}.x-unit must be one of #{Enum.join(@units, ", ")}"
        ),
        unless(is_nil(prop["x-clay"]) or prop["x-clay"] in @clay,
          do: "#{path}.x-clay must be one of #{Enum.join(@clay, ", ")}"
        ),
        unless(is_nil(prop["enum"]) or enum?(prop["enum"]),
          do: "#{path}.enum must be a list of strings or numbers"
        ),
        unless(is_nil(prop["pattern"]) or regex(prop["pattern"]),
          do: "#{path}.pattern isn't a regular expression"
        ),
        for(
          k <- ~w(minimum maximum),
          Map.has_key?(prop, k),
          not is_number(prop[k]),
          do: "#{path}.#{k} must be a number"
        ),
        for(
          k <- ~w(minItems maxItems),
          Map.has_key?(prop, k),
          not (is_integer(prop[k]) and prop[k] >= 0),
          do: "#{path}.#{k} must be a whole number"
        )
      ]
      |> List.flatten()
      |> Enum.reject(&is_nil/1)

    nested =
      case prop do
        %{"type" => "array", "items" => %{} = items} ->
          item_errors(items, "#{path}.items", opts)

        %{"type" => "array"} ->
          ["#{path} needs items (one schema)"]

        %{"type" => "object", "properties" => _} ->
          object_errors(prop, path, opts)

        _ ->
          []
      end

    default =
      if own == [] and nested == [] and Map.has_key?(prop, "default") do
        case cast_value(prop, prop["default"], "#{path}.default") do
          {:ok, _} -> []
          {:error, errors} -> errors
        end
      else
        []
      end

    own ++ nested ++ default
  end

  defp property_errors(_prop, path, _required?, _opts), do: ["#{path} must be a schema object"]

  # An array's items need neither a description nor a default.
  defp item_errors(items, path, opts) do
    items
    |> Map.put_new("description", "item")
    |> property_errors(path, true, opts)
  end

  defp enum?(list),
    do: is_list(list) and list != [] and Enum.all?(list, &(is_binary(&1) or is_number(&1)))

  defp regex(pattern) when is_binary(pattern) do
    case Regex.compile(pattern) do
      {:ok, re} -> re
      _ -> nil
    end
  end

  defp regex(_), do: nil

  ## Values

  @doc """
  Checks `value` against an object `schema`: fills defaults, coerces numeric
  strings, refuses unknown keys. `{:ok, value}` or `{:error, [message]}`.
  Project runs pass their tenant's printer catalogue as the fourth argument.
  """
  @spec cast(map(), term(), String.t()) :: {:ok, map()} | {:error, [String.t()]}
  def cast(schema, value, path \\ "params", printers \\ Clay.Settings.printers())
  def cast(schema, nil, path, printers), do: cast(schema, %{}, path, printers)
  def cast(schema, value, path, printers), do: cast_value(schema, value, path, printers)

  defp cast_value(schema, value, path),
    do: cast_value(schema, value, path, Clay.Settings.printers())

  defp cast_value(%{"type" => "object"} = schema, value, path, printers) when is_map(value) do
    case schema["properties"] do
      %{} = props ->
        required = Map.get(schema, "required", [])

        unknown =
          for k <- Map.keys(value) -- Map.keys(props),
              do:
                "#{path}.#{k} isn't a param (#{props |> Map.keys() |> Enum.sort() |> Enum.join(", ")})"

        {values, errors} =
          Enum.reduce(Enum.sort(props), {%{}, []}, fn {name, prop}, {acc, errs} ->
            cond do
              Map.has_key?(value, name) and not is_nil(value[name]) ->
                case cast_value(prop, value[name], "#{path}.#{name}", printers) do
                  {:ok, v} -> {Map.put(acc, name, v), errs}
                  {:error, e} -> {acc, errs ++ e}
                end

              Map.has_key?(prop, "default") ->
                {Map.put(acc, name, prop["default"]), errs}

              name in required ->
                {acc, errs ++ ["#{path}.#{name} is required"]}

              true ->
                {acc, errs}
            end
          end)

        clay = clay_errors(schema, values, path, printers)

        case unknown ++ errors ++ clay do
          [] -> {:ok, values}
          errors -> {:error, errors}
        end

      _ ->
        case clay_errors(schema, value, path, printers) do
          [] -> {:ok, value}
          errors -> {:error, errors}
        end
    end
  end

  defp cast_value(%{"type" => "object"}, value, path, _printers),
    do: {:error, ["#{path}: #{show(value)} isn't an object"]}

  defp cast_value(%{"type" => "array"} = schema, value, path, printers) when is_list(value) do
    {items, errors} =
      value
      |> Enum.with_index()
      |> Enum.reduce({[], []}, fn {v, i}, {acc, errs} ->
        case cast_value(schema["items"] || %{}, v, "#{path}[#{i}]", printers) do
          {:ok, v} -> {acc ++ [v], errs}
          {:error, e} -> {acc, errs ++ e}
        end
      end)

    n = length(value)

    errors =
      errors ++
        Enum.reject(
          [
            if(is_integer(schema["minItems"]) and n < schema["minItems"],
              do: "#{path} needs at least #{schema["minItems"]} items, it has #{n}"
            ),
            if(is_integer(schema["maxItems"]) and n > schema["maxItems"],
              do: "#{path} takes at most #{schema["maxItems"]} items, it has #{n}"
            )
          ],
          &is_nil/1
        )

    if errors == [], do: {:ok, items}, else: {:error, errors}
  end

  defp cast_value(%{"type" => "array"}, value, path, _printers),
    do: {:error, ["#{path}: #{show(value)} isn't a list"]}

  defp cast_value(%{"type" => type} = schema, value, path, _printers)
       when type in ~w(number integer) do
    case number(value, type) do
      {:ok, n} ->
        unit = if schema["x-unit"], do: " (#{schema["x-unit"]})", else: ""

        errors =
          Enum.reject(
            [
              if(is_number(schema["minimum"]) and n < schema["minimum"],
                do: "#{path}: #{show(n)} is below the minimum #{show(schema["minimum"])}#{unit}"
              ),
              if(is_number(schema["maximum"]) and n > schema["maximum"],
                do: "#{path}: #{show(n)} is above the maximum #{show(schema["maximum"])}#{unit}"
              ),
              enum_error(schema, n, path)
            ],
            &is_nil/1
          )

        if errors == [], do: {:ok, n}, else: {:error, errors}

      :error ->
        {:error,
         [
           "#{path}: #{show(value)} isn't #{if type == "integer", do: "a whole number", else: "a number"}"
         ]}
    end
  end

  defp cast_value(%{"type" => "string"} = schema, value, path, printers) when is_binary(value) do
    errors =
      Enum.reject(
        [
          enum_error(schema, value, path),
          with(
            %Regex{} = re <- regex(schema["pattern"]),
            false <- Regex.match?(re, value),
            do: "#{path}: #{show(value)} doesn't match #{schema["pattern"]}",
            else: (_ -> nil)
          )
        ],
        &is_nil/1
      ) ++ clay_errors(schema, value, path, printers)

    if errors == [], do: {:ok, value}, else: {:error, errors}
  end

  defp cast_value(%{"type" => "string"}, value, path, _printers),
    do: {:error, ["#{path}: #{show(value)} isn't a string"]}

  defp cast_value(%{"type" => "boolean"}, value, _path, _printers) when is_boolean(value),
    do: {:ok, value}

  defp cast_value(%{"type" => "boolean"}, "true", _path, _printers), do: {:ok, true}
  defp cast_value(%{"type" => "boolean"}, "false", _path, _printers), do: {:ok, false}

  defp cast_value(%{"type" => "boolean"}, value, path, _printers),
    do: {:error, ["#{path}: #{show(value)} isn't true or false"]}

  # An items schema without a type takes anything.
  defp cast_value(_schema, value, _path, _printers), do: {:ok, value}

  defp number(n, "integer") when is_integer(n), do: {:ok, n}
  defp number(n, "integer") when is_float(n) and n == trunc(n), do: {:ok, trunc(n)}
  defp number(n, "number") when is_number(n), do: {:ok, n}

  defp number(s, type) when is_binary(s) do
    case Float.parse(String.trim(s)) do
      {n, ""} ->
        number(if(n == trunc(n) and not String.contains?(s, "."), do: trunc(n), else: n), type)

      _ ->
        :error
    end
  end

  defp number(_, _), do: :error

  defp enum_error(%{"enum" => [_ | _] = enum}, value, path) do
    unless Enum.any?(enum, &(&1 == value)),
      do: "#{path}: #{show(value)} isn't one of #{Enum.map_join(enum, ", ", &to_string/1)}"
  end

  defp enum_error(_schema, _value, _path), do: nil

  ## x-clay

  defp clay_errors(%{"x-clay" => "color"}, value, path, _printers) do
    if is_binary(value) and value =~ @color,
      do: [],
      else: ["#{path}: #{show(value)} isn't a #rrggbb colour"]
  end

  defp clay_errors(%{"x-clay" => "printer"}, value, path, printers) do
    if Map.has_key?(printers, value),
      do: [],
      else: [
        "#{path}: #{show(value)} isn't a printer (#{printers |> Map.keys() |> Enum.sort() |> Enum.join(", ")})"
      ]
  end

  defp clay_errors(%{"x-clay" => "catalog"}, value, path, _printers) do
    if Clay.Hardware.item(value),
      do: [],
      else: ["#{path}: #{show(value)} isn't in the hardware catalog"]
  end

  defp clay_errors(%{"x-clay" => "region"}, value, path, _printers),
    do: region_errors(value, path)

  defp clay_errors(_schema, _value, _path, _printers), do: []

  @doc """
  Problems with a region (docs/PLUGINS.md 2.7): `{"include": [rule], "exclude": [rule]}`.
  References (`inside`, `near`, `selection`) are only checked for shape here;
  the run resolves them.
  """
  @spec region_errors(term(), String.t()) :: [String.t()]
  def region_errors(%{} = region, path) do
    keys =
      case Map.keys(region) -- ~w(include exclude) do
        [] -> []
        extra -> ["#{path} doesn't take #{Enum.join(extra, ", ")} (include, exclude)"]
      end

    rules =
      for key <- ~w(include exclude), Map.has_key?(region, key) do
        case region[key] do
          list when is_list(list) ->
            list
            |> Enum.with_index()
            |> Enum.flat_map(fn {rule, i} -> rule_errors(rule, "#{path}.#{key}[#{i}]") end)

          _ ->
            ["#{path}.#{key} must be a list of rules"]
        end
      end

    keys ++ List.flatten(rules)
  end

  def region_errors(value, path), do: ["#{path}: #{show(value)} isn't a region"]

  defp rule_errors(%{"side" => side} = rule, path) do
    only(rule, ~w(side within_deg), path) ++
      if(side in @sides, do: [], else: ["#{path}.side must be one of #{Enum.join(@sides, ", ")}"]) ++
      within(rule, path)
  end

  defp rule_errors(%{"normal" => n} = rule, path) do
    only(rule, ~w(normal within_deg), path) ++
      if(vec3?(n) and Enum.any?(n, &(&1 != 0)),
        do: [],
        else: ["#{path}.normal must be 3 numbers, not all 0"]
      ) ++
      within(rule, path)
  end

  defp rule_errors(%{"box" => box} = rule, path) do
    only(rule, ~w(box), path) ++
      case box do
        [a, b] ->
          if vec3?(a) and vec3?(b),
            do: [],
            else: ["#{path}.box must be [[x0, y0, z0], [x1, y1, z1]]"]

        _ ->
          ["#{path}.box must be [[x0, y0, z0], [x1, y1, z1]]"]
      end
  end

  defp rule_errors(%{"z" => z} = rule, path) do
    only(rule, ~w(z), path) ++
      case z do
        [a, b] when is_number(a) and is_number(b) -> []
        _ -> ["#{path}.z must be [z0, z1]"]
      end
  end

  defp rule_errors(%{"inside" => id} = rule, path) do
    only(rule, ~w(inside), path) ++ ref_errors(id, path <> ".inside")
  end

  defp rule_errors(%{"near" => id} = rule, path) do
    only(rule, ~w(near mm), path) ++
      ref_errors(id, path <> ".near") ++
      if(is_nil(rule["mm"]) or (is_number(rule["mm"]) and rule["mm"] > 0),
        do: [],
        else: ["#{path}.mm must be a number > 0"]
      )
  end

  defp rule_errors(%{"selection" => id} = rule, path) do
    only(rule, ~w(selection), path) ++ ref_errors(id, path <> ".selection")
  end

  defp rule_errors(%{"component" => c} = rule, path) do
    only(rule, ~w(component), path) ++
      if(c == "largest" or (is_integer(c) and c >= 0),
        do: [],
        else: [~s(#{path}.component must be "largest" or a number from 0)]
      )
  end

  defp rule_errors(%{"part" => part} = rule, path) do
    only(rule, ~w(part), path) ++ part_errors(part, path <> ".part")
  end

  defp rule_errors(rule, path),
    do: [
      "#{path}: #{show(rule)} isn't a region rule (side, normal, box, z, inside, near, selection, component, part)"
    ]

  # A part of the mesh's part tree (clay_py.parts): a point on the surface, and the part's
  # area when it was picked, on the render stl_sha256 names.
  defp part_errors(%{} = part, path) do
    only(part, ~w(at face area_mm2 part_mm2 stl_sha256), path) ++
      if(vec3?(part["at"]), do: [], else: ["#{path}.at must be a point [x, y, z]"]) ++
      check(part, "face", path, &(is_integer(&1) and &1 >= 0), "a face number from 0") ++
      check(part, "area_mm2", path, &(is_number(&1) and &1 > 0), "a number > 0") ++
      check(part, "part_mm2", path, &(is_number(&1) and &1 > 0), "a number > 0") ++
      check(part, "stl_sha256", path, &sha256?/1, "64 lowercase hex digits")
  end

  defp part_errors(part, path),
    do: ["#{path} must be {\"at\": [x, y, z], ...}, not #{show(part)}"]

  defp check(map, key, path, valid?, what) do
    if not Map.has_key?(map, key) or valid?.(map[key]),
      do: [],
      else: ["#{path}.#{key} must be #{what}"]
  end

  defp sha256?(value), do: is_binary(value) and value =~ ~r/\A[0-9a-f]{64}\z/

  defp ref_errors(id, _path) when is_binary(id), do: []
  defp ref_errors(_id, path), do: ["#{path} must name an object or selection id"]

  defp only(rule, keys, path) do
    case Map.keys(rule) -- keys do
      [] -> []
      extra -> ["#{path} doesn't take #{Enum.join(extra, ", ")}"]
    end
  end

  defp within(%{"within_deg" => d}, path) when not (is_number(d) and d > 0 and d <= 180),
    do: ["#{path}.within_deg must be between 0 and 180"]

  defp within(_rule, _path), do: []

  defp vec3?([a, b, c]), do: is_number(a) and is_number(b) and is_number(c)
  defp vec3?(_), do: false

  defp show(v) when is_binary(v), do: inspect(v)
  defp show(v) when is_float(v), do: v |> Float.round(6) |> :erlang.float_to_binary([:short])
  defp show(v) when is_integer(v), do: Integer.to_string(v)
  defp show(v), do: Jason.encode!(v)
end
