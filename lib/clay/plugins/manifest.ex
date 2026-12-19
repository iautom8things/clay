defmodule Clay.Plugins.Manifest do
  @moduledoc """
  Reads and checks `plugins/<id>/manifest.json` (docs/PLUGINS.md 2.3, 2.4).
  Every problem is reported at once, each prefixed with its field. A valid
  manifest comes back as its JSON map with defaults filled (`runtime`,
  `limits`, `capabilities`, `vendored`) and three keys of the host's own:
  `"dir"` (the plugin's absolute folder), `"sha256"` (of manifest.json) and
  `"param_order"` (the params as the file lists them, which `plugin_describe`
  and the chat card follow).
  """

  alias Clay.Plugins.Schema

  @kinds ~w(transform split generate analyze export-extra library)
  @categories ~w(surface fit mesh organize print import library)
  @envs ~w(clay-py own system)
  @input_types ~w(object objects image file)
  @output_types ~w(mesh scad image)
  @id ~r/\A[a-z0-9_]+\z/
  @semver ~r/\A\d+\.\d+\.\d+(?:[-+][0-9A-Za-z.\-+]*)?\z/
  @fields ~w(id version api_version title summary kind category keywords license vendored runtime limits capabilities inputs params outputs examples guide library extras)
  @host_cap 3_000_000

  def kinds, do: @kinds
  def categories, do: @categories

  @doc "The host's hard cap on triangles per mesh output."
  def triangle_cap, do: @host_cap

  @doc "`{:ok, manifest}` or `{:error, [message]}` for the plugin folder `dir`."
  @spec load(Path.t()) :: {:ok, map()} | {:error, [String.t()]}
  def load(dir) do
    path = Path.join(dir, "manifest.json")

    with {:ok, body} <- read(path),
         {:ok, map} <- decode(body) do
      case errors(map, dir) do
        [] ->
          {:ok,
           map
           |> fill()
           |> Map.put("param_order", param_order(body))
           |> Map.put("dir", dir)
           |> Map.put("sha256", :crypto.hash(:sha256, body) |> Base.encode16(case: :lower))}

        errors ->
          {:error, errors}
      end
    end
  end

  defp read(path) do
    case File.read(path) do
      {:ok, body} -> {:ok, body}
      {:error, reason} -> {:error, ["manifest.json: #{:file.format_error(reason)}"]}
    end
  end

  defp decode(body) do
    case Jason.decode(body) do
      {:ok, %{} = map} -> {:ok, map}
      {:ok, _} -> {:error, ["manifest.json must be a JSON object"]}
      {:error, e} -> {:error, ["manifest.json: #{Exception.message(e)}"]}
    end
  end

  # JSON objects have no order once decoded; a card lists params as the author did.
  defp param_order(body) do
    with {:ok, %Jason.OrderedObject{} = m} <- Jason.decode(body, objects: :ordered_objects),
         %Jason.OrderedObject{} = params <- m["params"],
         %Jason.OrderedObject{values: props} <- params["properties"] do
      Enum.map(props, &elem(&1, 0))
    else
      _ -> []
    end
  end

  defp fill(m) do
    m
    |> Map.put_new("vendored", [])
    |> Map.put_new("capabilities", [])
    |> then(fn m ->
      if m["kind"] == "library",
        do: m,
        else:
          Map.update!(m, "runtime", &Map.put_new(&1, "timeout_s", 120))
          |> Map.update("limits", default_limits(), &Map.merge(default_limits(), &1))
    end)
  end

  defp default_limits, do: %{"max_triangles" => 1_000_000, "max_growth_mm" => 5}

  @doc "Every problem with manifest map `m` of the plugin in `dir`."
  @spec errors(map(), Path.t()) :: [String.t()]
  def errors(m, dir) do
    library? = m["kind"] == "library"

    [
      case Map.keys(m) -- @fields do
        [] -> nil
        extra -> "unknown fields: #{Enum.join(extra, ", ")}"
      end,
      id_error(m["id"], dir),
      unless(is_binary(m["version"]) and m["version"] =~ @semver,
        do: "version must be semver, such as 1.0.0"
      ),
      unless(m["api_version"] == 1, do: "api_version must be 1"),
      title_error(m["title"]),
      summary_error(m["summary"]),
      unless(m["kind"] in @kinds, do: "kind must be one of #{Enum.join(@kinds, ", ")}"),
      unless(m["category"] in @categories,
        do: "category must be one of #{Enum.join(@categories, ", ")}"
      ),
      keywords_error(m["keywords"]),
      unless(is_binary(m["license"]) and m["license"] != "",
        do: "license must be an SPDX id (LicenseRef-Clay for Clay's own code)"
      ),
      vendored_errors(Map.get(m, "vendored", []), dir),
      capabilities_error(Map.get(m, "capabilities", [])),
      file_error(m["guide"], dir, "guide"),
      if(library?, do: library_errors(m, dir), else: runnable_errors(m, dir)),
      if(m["kind"] == "export-extra", do: extras_errors(m["extras"], dir)),
      if(m["kind"] != "export-extra" and Map.has_key?(m, "extras"),
        do: "extras is only for kind export-extra"
      ),
      if(not library? and Map.has_key?(m, "library"), do: "library is only for kind library")
    ]
    |> List.flatten()
    |> Enum.reject(&is_nil/1)
    |> then(fn errors ->
      # Examples are checked against inputs and params, so only once those hold.
      if errors == [], do: examples_errors(m), else: errors ++ examples_count_error(m)
    end)
  end

  defp id_error(id, dir) do
    cond do
      not (is_binary(id) and id =~ @id) ->
        "id must match [a-z0-9_]+"

      id != Path.basename(dir) ->
        "id #{inspect(id)} must be the folder's name, #{Path.basename(dir)}"

      true ->
        nil
    end
  end

  defp title_error(title) do
    words = if is_binary(title), do: length(String.split(title)), else: 0
    unless words in 1..4, do: "title must be 1 to 4 words"
  end

  defp summary_error(summary) do
    cond do
      not is_binary(summary) or String.trim(summary) == "" ->
        "summary must be one sentence"

      String.length(summary) > 160 ->
        "summary is #{String.length(summary)} characters; 160 at most"

      true ->
        nil
    end
  end

  defp keywords_error(keywords) do
    unless is_list(keywords) and length(keywords) in 3..30 and
             Enum.all?(keywords, &(is_binary(&1) and &1 != "")),
           do: "keywords must be 3 to 30 words or short phrases"
  end

  defp vendored_errors(list, dir) when is_list(list) do
    for {v, i} <- Enum.with_index(list) do
      case v do
        %{} ->
          missing =
            for k <- ~w(name version license url path), not is_binary(v[k]), do: k

          [
            if(missing != [], do: "vendored[#{i}] needs #{Enum.join(missing, ", ")}"),
            if(is_binary(v["path"]) and not File.exists?(Path.join(dir, v["path"])),
              do: "vendored[#{i}].path #{v["path"]} doesn't exist"
            )
          ]

        _ ->
          "vendored[#{i}] must be an object"
      end
    end
  end

  defp vendored_errors(_list, _dir), do: "vendored must be a list"

  defp capabilities_error(caps) do
    unless is_list(caps) and Enum.all?(caps, &(&1 in ["plan"])),
      do: ~s(capabilities must be a list of "plan")
  end

  defp file_error(file, dir, field) do
    cond do
      not is_binary(file) or file == "" -> "#{field} must name a file in the plugin's folder"
      not File.regular?(Path.join(dir, file)) -> "#{field} #{file} doesn't exist"
      true -> nil
    end
  end

  defp library_errors(m, dir) do
    [
      for(
        f <- ~w(runtime inputs params outputs),
        Map.has_key?(m, f),
        do: "a library takes no #{f}"
      ),
      case m["library"] do
        %{"paths" => [_ | _] = paths, "includes" => [_ | _] = includes} = lib ->
          [
            case Map.keys(lib) -- ~w(paths includes) do
              [] -> nil
              extra -> "library doesn't take #{Enum.join(extra, ", ")}"
            end,
            for(
              p <- paths,
              not (is_binary(p) and File.dir?(Path.join(dir, p))),
              do: "library.paths: #{inspect(p)} isn't a folder in the plugin"
            ),
            for(
              inc <- includes,
              not (is_binary(inc) and
                     Enum.any?(
                       paths,
                       &(is_binary(&1) and File.regular?(Path.join([dir, &1, inc])))
                     )),
              do: "library.includes: #{inspect(inc)} isn't in any of its paths"
            )
          ]

        _ ->
          ~s(library must be {"paths": ["lib"], "includes": ["X/std.scad"]})
      end
    ]
  end

  defp runnable_errors(m, dir) do
    [
      runtime_errors(m["runtime"], dir),
      limits_errors(Map.get(m, "limits", %{})),
      inputs_errors(m["inputs"]),
      Schema.errors(m["params"]),
      outputs_errors(m["outputs"], m["kind"])
    ]
  end

  defp runtime_errors(%{} = rt, dir) do
    [
      case Map.keys(rt) -- ~w(env entry timeout_s) do
        [] -> nil
        extra -> "runtime doesn't take #{Enum.join(extra, ", ")}"
      end,
      unless(rt["env"] in @envs, do: "runtime.env must be one of #{Enum.join(@envs, ", ")}"),
      file_error(rt["entry"], dir, "runtime.entry"),
      unless(
        is_nil(rt["timeout_s"]) or (is_integer(rt["timeout_s"]) and rt["timeout_s"] in 1..600),
        do: "runtime.timeout_s must be 1 to 600"
      ),
      if(rt["env"] == "own",
        do:
          for(
            f <- ~w(pyproject.toml uv.lock),
            not File.regular?(Path.join(dir, f)),
            do: "runtime.env own needs #{f} in the plugin's folder"
          )
      ),
      if(
        rt["env"] == "system" and is_binary(rt["entry"]) and
          File.regular?(Path.join(dir, rt["entry"])) and
          not executable?(Path.join(dir, rt["entry"])),
        do: "runtime.entry #{rt["entry"]} must be executable for env system"
      )
    ]
  end

  defp runtime_errors(_rt, _dir), do: ~s(runtime must be {"env", "entry", "timeout_s"})

  defp executable?(path) do
    case File.stat(path) do
      {:ok, %{mode: mode}} -> Bitwise.band(mode, 0o111) != 0
      _ -> false
    end
  end

  defp limits_errors(%{} = l) do
    [
      case Map.keys(l) -- ~w(max_triangles max_growth_mm) do
        [] -> nil
        extra -> "limits doesn't take #{Enum.join(extra, ", ")}"
      end,
      unless(
        is_nil(l["max_triangles"]) or
          (is_integer(l["max_triangles"]) and l["max_triangles"] in 1..@host_cap),
        do: "limits.max_triangles must be 1 to 3,000,000"
      ),
      unless(
        is_nil(l["max_growth_mm"]) or (is_number(l["max_growth_mm"]) and l["max_growth_mm"] >= 0),
        do: "limits.max_growth_mm must be a number >= 0"
      )
    ]
  end

  defp limits_errors(_), do: "limits must be an object"

  defp inputs_errors(slots) when is_list(slots) do
    names = for %{"name" => n} <- slots, do: n

    dupes = for {n, c} <- Enum.frequencies(names), c > 1, do: "inputs: #{n} is named twice"

    dupes ++
      for {slot, i} <- Enum.with_index(slots) do
        label = "inputs[#{i}]"

        case slot do
          %{} ->
            [
              case Map.keys(slot) -- ~w(name type required description accept neighbours) do
                [] -> nil
                extra -> "#{label} doesn't take #{Enum.join(extra, ", ")}"
              end,
              unless(is_binary(slot["name"]) and slot["name"] =~ @id,
                do: "#{label}.name must match [a-z0-9_]+"
              ),
              unless(slot["type"] in @input_types,
                do: "#{label}.type must be one of #{Enum.join(@input_types, ", ")}"
              ),
              unless(is_boolean(slot["required"]), do: "#{label}.required must be true or false"),
              unless(is_binary(slot["description"]) and slot["description"] != "",
                do: "#{label} needs a description"
              ),
              if(slot["type"] == "file" and not accept?(slot["accept"]),
                do: ~s(#{label}: a file slot needs accept, such as [".svg"])
              ),
              if(
                Map.has_key?(slot, "neighbours") and
                  not (slot["type"] == "object" and is_boolean(slot["neighbours"])),
                do: "#{label}.neighbours must be true or false, on an object slot"
              ),
              if(
                slot["type"] != "file" and Map.has_key?(slot, "accept") and
                  not accept?(slot["accept"]),
                do: ~s(#{label}.accept must be a list of extensions, such as [".png"])
              )
            ]

          _ ->
            "#{label} must be an object"
        end
      end
  end

  defp inputs_errors(_), do: "inputs must be a list of slots"

  defp accept?(list),
    do:
      is_list(list) and list != [] and
        Enum.all?(list, &(is_binary(&1) and String.starts_with?(&1, ".")))

  defp outputs_errors(outputs, kind) when is_list(outputs) do
    for {o, i} <- Enum.with_index(outputs) do
      case o do
        %{"name" => name, "type" => type, "description" => d} = o
        when is_binary(name) and is_binary(d) ->
          [
            case Map.keys(o) -- ~w(name type description) do
              [] -> nil
              extra -> "outputs[#{i}] doesn't take #{Enum.join(extra, ", ")}"
            end,
            unless(type in @output_types,
              do: "outputs[#{i}].type must be one of #{Enum.join(@output_types, ", ")}"
            ),
            if(kind in ~w(transform split) and type == "scad",
              do: "outputs[#{i}]: a #{kind} makes meshes, not scad"
            )
          ]

        _ ->
          ~s(outputs[#{i}] must be {"name", "type", "description"})
      end
    end ++
      if(kind in ~w(transform split) and not Enum.any?(outputs, &match?(%{"type" => "mesh"}, &1)),
        do: ["outputs: a #{kind} declares a mesh output"],
        else: []
      )
  end

  defp outputs_errors(_outputs, _kind), do: "outputs must be a list"

  defp extras_errors(%{"schema" => schema, "hook" => hook} = extras, dir) do
    [
      case Map.keys(extras) -- ~w(schema hook) do
        [] -> nil
        extra -> "extras doesn't take #{Enum.join(extra, ", ")}"
      end,
      Schema.errors(schema, "extras.schema", defaults: false),
      file_error(hook, dir, "extras.hook")
    ]
  end

  defp extras_errors(_extras, _dir),
    do: ~s(an export-extra needs extras: {"schema": {...}, "hook": "hook.py"})

  defp examples_count_error(m) do
    min = if m["kind"] == "library", do: 1, else: 2

    if is_list(m["examples"]) and length(m["examples"]) >= min,
      do: [],
      else: ["examples must list at least #{min}"]
  end

  defp examples_errors(m) do
    min = if m["kind"] == "library", do: 1, else: 2

    case m["examples"] do
      list when is_list(list) and length(list) >= min ->
        list
        |> Enum.with_index()
        |> Enum.flat_map(fn {ex, i} -> example_errors(m, ex, "examples[#{i}]") end)

      _ ->
        ["examples must list at least #{min}"]
    end
  end

  defp example_errors(%{"kind" => "library"}, ex, label) do
    case ex do
      %{"say" => say, "scad" => scad} when is_binary(say) and is_binary(scad) ->
        case Map.keys(ex) -- ~w(say scad) do
          [] -> []
          extra -> ["#{label} doesn't take #{Enum.join(extra, ", ")}"]
        end

      _ ->
        [~s(#{label} must be {"say", "scad"})]
    end
  end

  defp example_errors(m, ex, label) do
    case ex do
      %{"say" => say} when is_binary(say) ->
        [
          case Map.keys(ex) -- ~w(say inputs params) do
            [] -> nil
            extra -> "#{label} doesn't take #{Enum.join(extra, ", ")}"
          end,
          example_inputs_errors(m["inputs"], Map.get(ex, "inputs", %{}), label),
          case Schema.cast(m["params"], Map.get(ex, "params", %{}), "#{label}.params") do
            {:ok, _} -> nil
            {:error, errors} -> errors
          end
        ]
        |> List.flatten()
        |> Enum.reject(&is_nil/1)

      _ ->
        [~s(#{label} must be {"say", "inputs", "params"})]
    end
  end

  defp example_inputs_errors(slots, %{} = inputs, label) do
    names = Enum.map(slots, & &1["name"])

    unknown =
      for k <- Map.keys(inputs) -- names,
          do: "#{label}.inputs.#{k} isn't an input (#{Enum.join(names, ", ")})"

    missing =
      for %{"name" => n, "required" => true} <- slots,
          not Map.has_key?(inputs, n),
          do: "#{label}.inputs.#{n} is required"

    wrong =
      for %{"name" => n, "type" => type} <- slots,
          Map.has_key?(inputs, n),
          not input_shape?(type, inputs[n]),
          do: "#{label}.inputs.#{n} must be #{input_shape(type)}"

    unknown ++ missing ++ wrong
  end

  defp example_inputs_errors(_slots, _inputs, label), do: ["#{label}.inputs must be an object"]

  @doc "Whether `value` has the shape `plugin_run` takes for an input slot of `type`."
  def input_shape?("objects", v), do: is_list(v) and v != [] and Enum.all?(v, &is_binary/1)
  def input_shape?(_type, v), do: is_binary(v) and v != ""

  @doc "How a slot of `type` is passed, for messages."
  def input_shape("object"), do: "an object id"
  def input_shape("objects"), do: "a list of object ids"
  def input_shape(_), do: "a project-relative path"
end
