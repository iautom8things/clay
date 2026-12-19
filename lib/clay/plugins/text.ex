defmodule Clay.Plugins.Text do
  @moduledoc """
  The text the agent reads (docs/PLUGINS.md 5): search hits, a plugin's
  description with its params, examples and guide, and what a run did.
  Everything comes from the manifest and `run.json`, so it can't drift from
  what the host checks.
  """

  alias Clay.Plugins.Check

  @guide_limit 6000

  ## plugins_search

  @doc "plugins_search's text for `query`, its hits and every valid plugin."
  @spec search(String.t(), [{map(), float()}], [map()]) :: String.t()
  def search(query, [], all) do
    groups =
      all
      |> Enum.group_by(& &1["category"])
      |> Enum.sort()
      |> Enum.map(fn {category, ms} ->
        "#{category}:\n" <>
          Enum.map_join(ms, "\n", &"- #{&1["id"]} (#{&1["kind"]}): #{&1["summary"]}")
      end)

    case groups do
      [] ->
        ~s(No plugin matches "#{query}". No plugins are installed.)

      _ ->
        ~s(No plugin matches "#{query}". Every plugin, by category:\n) <> Enum.join(groups, "\n")
    end
  end

  def search(query, hits, _all) do
    lines =
      hits
      |> Enum.with_index(1)
      |> Enum.map(fn {{m, _score}, i} ->
        say =
          case m["examples"] do
            [%{"say" => say} | _] -> ~s( Say: "#{say}".)
            _ -> ""
          end

        "#{i}. #{m["id"]} (#{m["kind"]}): #{m["summary"]}#{say}"
      end)

    Enum.join([~s(Plugins for "#{query}":) | lines], "\n") <>
      "\nplugin_describe the one you pick before its first plugin_run."
  end

  ## plugin_describe

  @doc "plugin_describe's text for a valid manifest."
  @spec describe(map()) :: String.t()
  def describe(%{"kind" => "library"} = m) do
    includes = Enum.map_join(m["library"]["includes"], "\n", &"include <#{&1}>")

    examples =
      Enum.map_join(m["examples"], "\n", fn ex ->
        ~s(- "#{ex["say"]}":\n) <> indent(ex["scad"])
      end)

    [
      "#{m["id"]} #{m["version"]}: #{m["title"]} (library, #{m["license"]}).",
      m["summary"],
      "It is on OpenSCAD's include path; write in your .scad:\n" <> includes,
      vendored(m),
      "Examples:\n" <> examples,
      guide(m)
    ]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join("\n")
  end

  def describe(m) do
    [
      "#{m["id"]} #{m["version"]}: #{m["title"]} (#{m["kind"]}, #{m["license"]}).",
      m["summary"],
      Enum.map_join(m["inputs"], "\n", &input_line(&1, m)),
      params(m["params"], m["param_order"] || []),
      outputs(m),
      if("plan" in m["capabilities"],
        do:
          ~s(It can plan first: plugin_run with "plan": true shows what it would do and changes nothing.)
      ),
      vendored(m),
      "Examples:\n" <>
        Enum.map_join(m["examples"], "\n", fn ex ->
          call =
            Jason.OrderedObject.new([
              {"plugin", m["id"]},
              {"inputs", ex["inputs"] || %{}},
              {"params", ex["params"] || %{}}
            ])

          ~s(- "#{ex["say"]}": #{Jason.encode!(call)})
        end),
      "Limits: #{Check.count(m["limits"]["max_triangles"])} triangles, #{m["runtime"]["timeout_s"]} s.",
      guide(m)
    ]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join("\n")
  end

  @doc "plugin_describe's text for a broken plugin."
  def broken(dir, errors),
    do:
      "#{Path.basename(dir)} is broken, so it can't run:\n" <>
        Enum.map_join(errors, "\n", &"- #{&1}")

  defp input_line(slot, m) do
    need = if slot["required"], do: "required", else: "optional"
    type = if slot["type"] in ~w(object), do: "", else: "#{slot["type"]}, "
    accept = if slot["accept"], do: " (#{Enum.join(slot["accept"], ", ")})", else: ""

    after_ =
      case {m["kind"], slot["type"]} do
        {"transform", "object"} ->
          " It keeps its id; its old geometry stays as <id>_src."

        {"split", "object"} ->
          " Piece 1 keeps its id; the other pieces become new parts pinned to it."

        _ ->
          ""
      end

    "Input #{slot["name"]} (#{type}#{need})#{accept}: #{slot["description"]}#{after_}"
  end

  # In the author's order, which leads with what matters; any it doesn't list, A to Z.
  defp params(%{"properties" => props} = schema, order) when map_size(props) > 0 do
    required = schema["required"] || []
    names = Enum.filter(order, &Map.has_key?(props, &1))
    names = names ++ (props |> Map.keys() |> Enum.sort() |> Enum.reject(&(&1 in names)))

    "Params:\n" <>
      Enum.map_join(names, "\n", fn name -> param_line(name, props[name], name in required) end)
  end

  defp params(_schema, _order), do: "Params: none."

  defp param_line(name, p, required?) do
    facts =
      [
        type(p),
        p["x-unit"],
        if(required?, do: "required", else: "default #{Jason.encode!(p["default"])}"),
        range(p)
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.join(", ")

    choices =
      if is_list(p["enum"]), do: "; " <> Enum.map_join(p["enum"], ", ", &to_string/1), else: ""

    line = "- #{name} (#{facts}#{choices}): #{p["description"]}"

    case p do
      %{"type" => "object", "properties" => %{} = sub} when map_size(sub) > 0 ->
        line <> "\n" <> sub_lines(name, sub, p["required"] || [])

      # A list of objects: each item's fields, as name[].field.
      %{"type" => "array", "items" => %{"type" => "object", "properties" => %{} = sub} = item}
      when map_size(sub) > 0 ->
        line <> "\n" <> sub_lines("#{name}[]", sub, item["required"] || [])

      _ ->
        line
    end
  end

  defp sub_lines(name, sub, required) do
    sub
    |> Enum.sort()
    |> Enum.map_join("\n", fn {k, v} -> "  " <> param_line("#{name}.#{k}", v, k in required) end)
  end

  defp type(%{"x-clay" => clay}) when clay in ~w(region color printer), do: clay
  defp type(%{"x-clay" => "catalog"}), do: "catalog item"
  defp type(%{"type" => "array", "items" => %{"type" => t}}), do: "list of #{t}"
  defp type(%{"type" => t}), do: t

  defp range(%{"minimum" => lo, "maximum" => hi}), do: "#{num(lo)} to #{num(hi)}"
  defp range(%{"minimum" => lo}), do: "at least #{num(lo)}"
  defp range(%{"maximum" => hi}), do: "at most #{num(hi)}"
  defp range(_), do: nil

  defp outputs(%{"kind" => kind, "outputs" => outs}) do
    lead =
      case kind do
        "transform" ->
          "the object, changed in place"

        "split" ->
          "the pieces, piece 1 in place of the object, plus dowels or other hardware and joints"

        "generate" ->
          "new objects, placed beside the parts"

        "analyze" ->
          "a report and pictures; the scene doesn't change"

        "export-extra" ->
          "print extras stored on the parts, applied when the 3MF is exported"
      end

    detail = Enum.map_join(outs, "; ", &"#{&1["name"]} (#{&1["type"]}): #{&1["description"]}")
    "Output: #{lead}. #{detail}"
  end

  defp vendored(%{"vendored" => [_ | _] = v}),
    do:
      "Ships: " <>
        Enum.map_join(v, ", ", &"#{&1["name"]} #{&1["version"]} (#{&1["license"]})") <> "."

  defp vendored(_m), do: nil

  defp guide(m) do
    case File.read(Path.join(m["dir"], m["guide"])) do
      {:ok, text} ->
        text = String.trim(text)

        if String.length(text) > @guide_limit,
          do:
            String.slice(text, 0, @guide_limit) <>
              "\n(The guide goes on; Clay cut it at 6,000 characters.)",
          else: text

      _ ->
        nil
    end
  end

  defp indent(text), do: text |> String.split("\n") |> Enum.map_join("\n", &("    " <> &1))

  ## plugin_run

  @doc "plugin_run's text for a finished run (`run.json` plus `placed`)."
  @spec run(map()) :: String.t()
  def run(run) do
    [
      first_line(run),
      run["summary"],
      Enum.map(run["warnings"] || [], &"Warning: #{&1}"),
      split_lines(run),
      data_lines(run),
      fit_line(run),
      revision_line(run)
    ]
    |> List.flatten()
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join("\n")
  end

  defp first_line(%{"mode" => "plan"} = run),
    do: "#{who(run)} planned this; nothing changed. #{secs(run)}"

  defp first_line(%{"placed" => %{"mode" => "derive", "object" => id} = p} = run) do
    case p["added"] do
      [] ->
        "#{who(run)} #{if p["rerun"], do: "remade", else: "made"} #{id} from #{p["source"]}: #{mesh_facts(run, id)}. #{secs(run)}"

      added ->
        pieces = Enum.map_join([id | added], ", ", &"#{&1} (#{size(run, &1)} mm)")
        "#{who(run)} cut #{id} into #{length(added) + 1} pieces: #{pieces}. #{secs(run)}"
    end
  end

  defp first_line(%{"placed" => %{"mode" => "new", "added" => [_ | _] = added}} = run) do
    made = Enum.map_join(added, ", ", &"#{&1} (#{mesh_facts(run, &1)})")
    "#{who(run)} made #{made}. #{secs(run)}"
  end

  defp first_line(%{"placed" => %{"extras" => [_ | _] = ids}} = run),
    do: "#{who(run)} set print extras on #{Enum.join(ids, ", ")}. #{secs(run)}"

  defp first_line(%{"kind" => "analyze"} = run) do
    on = if run["object"], do: " at #{run["object"]}", else: ""
    "#{who(run)} looked#{on}; nothing changed. #{secs(run)}"
  end

  defp first_line(run), do: "#{who(run)} ran; nothing changed. #{secs(run)}"

  defp who(run), do: "#{run["plugin"]} #{run["version"]}"
  defp secs(run), do: "#{num(run["duration_s"] || 0)} s."

  defp mesh_facts(run, id) do
    case Enum.find(run["outputs"] || [], &(&1["object"] == id)) do
      %{"bbox" => %{"size" => s}} = o ->
        closed = if o["closed"], do: ", closed", else: ", open"
        "#{Enum.map_join(s, " x ", &num/1)} mm, #{Check.count(o["triangles"])} triangles#{closed}"

      _ ->
        "a .scad part"
    end
  end

  defp size(run, id) do
    case Enum.find(run["outputs"] || [], &(&1["object"] == id)) do
      %{"bbox" => %{"size" => s}} -> Enum.map_join(s, " x ", &num/1)
      _ -> "?"
    end
  end

  defp split_lines(%{"placed" => %{"hardware" => hw, "joints" => joints}} = run)
       when hw != [] or joints != [] do
    items =
      run["hardware_items"] ||
        %{}

    hw_line =
      if hw != [] do
        counts =
          items
          |> Map.values()
          |> Enum.frequencies()
          |> Enum.map_join(", ", fn {label, n} -> "#{n} #{label}" end)

        counts = if counts == "", do: "#{length(hw)} hardware", else: counts
        "Added #{counts} (#{Enum.join(hw, ", ")})"
      end

    joint_line = if joints != [], do: "joints #{Enum.join(joints, ", ")}"

    [
      Enum.join(Enum.reject([hw_line, joint_line], &is_nil/1), ", ") <> ".",
      "check_assembly next: the pieces are an assembly now."
    ]
  end

  defp split_lines(_run), do: nil

  defp data_lines(%{"kind" => kind, "data" => %{} = data})
       when kind == "analyze" and map_size(data) > 0 do
    data
    |> Enum.sort()
    |> Enum.map(fn {k, v} -> "#{k}: #{if is_binary(v), do: v, else: Jason.encode!(v)}" end)
    |> Enum.filter(&(String.length(&1) <= 200))
  end

  # A curve split (docs/PLUGINS.md 8.1): the plug, the seams, and the seeds as this render
  # resolved them, for a show_user proposal or the next run.
  defp data_lines(%{"kind" => "split", "data" => %{"seams" => [_ | _] = seams} = data}) do
    [
      "plug: #{Jason.encode!(data["plug"])}",
      "seams: #{length(seams)}, #{Enum.count(seams, & &1["added"])} added",
      "seeds: #{Jason.encode!(data["seeds"] || [])}"
    ]
    |> Enum.filter(&(String.length(&1) <= 2000))
  end

  defp data_lines(_run), do: nil

  defp fit_line(%{"fit_saved" => text}) when is_binary(text), do: text
  defp fit_line(_), do: nil

  defp revision_line(%{"revision" => n, "before" => b}) when is_integer(n) and is_integer(b),
    do: "Saved as revision ##{n}; restore ##{b} to undo."

  defp revision_line(%{"revision" => n}) when is_integer(n), do: "Saved as revision ##{n}."
  defp revision_line(_run), do: nil

  @doc "A number as people read it: 0.6, 42, 12.5."
  def num(x) when is_float(x),
    do: x |> Float.round(1) |> then(&if(&1 == trunc(&1), do: trunc(&1), else: &1)) |> to_string()

  def num(x), do: to_string(x)

  @doc ~s(A fit as plugin_run reports it: "Saved the PLA fit for the X1C: slip 0.15, ...")
  def fit_saved(printer, material, fit) do
    hole = fit["hole"]
    hole = if is_number(hole) and hole > 0, do: "+#{fmt(hole)}", else: fmt(hole)

    "Saved the #{String.upcase(material)} fit for the #{short_printer(printer)}: slip #{fmt(fit["slip"])}, press #{fmt(fit["press"])}, free #{fmt(fit["free"])}, hole #{hole}, $slop #{fmt(fit["slop"])}. Parts use it from their next render."
  end

  defp short_printer(%{"title" => "Bambu Lab " <> rest}), do: rest
  defp short_printer(%{"title" => t}), do: t

  defp fmt(x) when is_float(x), do: :erlang.float_to_binary(x, [:short])
  defp fmt(x), do: to_string(x)
end
