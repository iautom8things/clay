defmodule Clay.MCP.Tools.View do
  @moduledoc """
  `show_user`: points the user's live viewer at something (docs/AGENT.md,
  "Showing the user"). `look` is the agent's own eyes; this moves the user's.

  The request goes over the project's PubSub topic to every open
  `ClayWeb.ProjectLive`, which selects the object and sets the guide step, and
  passes the camera, section, explode, motion time and tab on to the viewer
  hook. The hook switches the tab only while no text field has the focus, so a
  user typing a message keeps the composer. Each open page acknowledges, so
  the tool can say whether anyone saw it.
  """

  @behaviour Clay.MCP.ToolGroup

  import Clay.MCP.ToolGroup

  alias Clay.{Chat, Guide, Scene}
  alias Clay.MCP.Tools

  @tabs ~w(chat objects tune media assemble print laser)
  # The first page answers within milliseconds; others get a moment more.
  @wait_ms 1500
  @more_ms 150

  @impl Clay.MCP.ToolGroup
  def definitions do
    look = Tools.look_props()

    [
      tool(
        "show_user",
        """
        Point the user's live 3D view at what you are telling them about: the camera (a named `view`, or azimuth and elevation as in look, around `center` at `distance` or `size`, or framing `fit`), an object to `select`, a `section`, `explode`, motion `t`, an assembly guide `step`, or a `tab`; or open the Texture panel on a part, preset (`texture`), for them to try textures and apply one; or open Colors on a part with paint you propose (`color`), for them to check, adjust and apply; or open Curve split on a part with the piece you propose to cut off (`curve_split`), for them to adjust the cut and its plug and start it. Changes only what they see, never the design. A tab doesn't switch while they type.\
        """,
        %{
          view: %{type: "string", enum: ~w(iso front back left right top bottom)},
          azimuth: look.azimuth,
          elevation: look.elevation,
          distance: %{type: "number", description: "mm from the camera to `center`."},
          center: look.center,
          size: look.size,
          fit: look.fit,
          select: %{type: "string", description: ~s|Object id to select; "" clears it.|},
          section: %{
            anyOf: [Map.delete(look.section, :description), %{type: "boolean"}],
            description:
              ~s|As look's, e.g. {"axis": "z", "offset": 12, "keep": "below"}; false removes it.|
          },
          explode: %{type: "number", description: "0 to 1; 0 puts things back."},
          t: look.t,
          step: %{type: "integer", description: "Assembly guide step to play; opens Assemble."},
          tab: %{
            type: "string",
            enum: @tabs,
            description:
              "print opens Print mode (the parts laid out on the printer's plates, with the print file), laser the Laser sheet."
          },
          texture: %{
            anyOf: [
              %{
                type: "object",
                properties: %{
                  object: %{type: "string", description: "The part to texture."},
                  params: %{
                    type: "object",
                    description:
                      "Texture plugin params to preset (plugin_describe texture): pattern, scale, depth, direction, region, ..."
                  }
                },
                required: ["object"]
              },
              %{type: "boolean"}
            ],
            description:
              ~s|Opens the Texture panel on a part with these settings, where the user sees it live on the part, adjusts it and applies it, e.g. {"object": "lid", "params": {"pattern": "hex", "region": {"include": [{"side": "sides"}]}}}. false closes it.|
          },
          color: %{
            anyOf: [
              %{
                type: "object",
                properties: %{
                  object: %{type: "string", description: "The part to paint."},
                  strokes: %{
                    type: "array",
                    description:
                      ~s|Paint to propose: each {"color": "#rrggbb", "material": "pla", "part": {"at": [x, y, z], ...}} with a part rule (docs/PLUGINS.md 2.7), or {"erase": true, "part": ...} for the part's own colour. A smaller part's stroke sits on top of a bigger one's in any order; strokes on equal parts go later over earlier. Without strokes it opens on the part's paint.|,
                    items: %{type: "object"}
                  }
                },
                required: ["object"]
              },
              %{type: "boolean"}
            ],
            description:
              ~s|Opens Colors on a part with these strokes unapplied: the user sees them on the model, changes what they like and applies, e.g. {"object": "boy", "strokes": [{"color": "#f7e6de", "material": "pla", "part": {"at": [0.4, -11.8, 88.2]}}]}. false closes it.|
          },
          curve_split: %{
            anyOf: [
              %{
                type: "object",
                properties: %{
                  object: %{type: "string", description: "The part to cut."},
                  params: %{
                    type: "object",
                    description:
                      "curve_split plugin params (plugin_describe curve_split): seeds or a curve that mark the piece, and fill, height, taper, area, fit, tolerance, plug_on."
                  }
                },
                required: ["object"]
              },
              %{type: "boolean"}
            ],
            description:
              ~s|Opens Curve split on a part with the piece marked and the cut worked out, uncut: the user sees the seam and the plug, adjusts them and starts the cut, e.g. {"object": "boy", "params": {"seeds": [{"at": [-15.6, -3.6, 34.5]}]}}. false closes it.|
          }
        }
      )
    ]
  end

  @impl Clay.MCP.ToolGroup
  def run("show_user", args, project) do
    scene = Scene.load(project)
    fit = list(args["fit"])

    with :ok <- draft_view(project, args),
         :ok <- known(scene, fit ++ List.wrap(blank(args["select"]))),
         :ok <- one_panel(args),
         {:ok, section} <- section(project, args["section"], fit, num(args["t"]) || 0),
         {:ok, step, tab} <- step_and_tab(project, scene, args["step"], args["tab"]),
         {:ok, texture} <- texture(scene, args["texture"]),
         {:ok, color} <- color(project, scene, args["color"]),
         {:ok, curve_split} <- curve_split(project, scene, args["curve_split"]) do
      payload =
        %{
          "camera" => camera(args, fit),
          "section" => section,
          "explode" => clamp(num(args["explode"])),
          "t" => clamp(num(args["t"])),
          "step" => step,
          "tab" => tab,
          "texture" => texture,
          "color" => color,
          "curve_split" => curve_split
        }
        |> Map.reject(fn {_k, v} -> is_nil(v) end)
        |> then(
          &if(is_binary(args["select"]),
            do: Map.put(&1, "select", blank(args["select"])),
            else: &1
          )
        )

      if payload == %{} do
        error(
          "Nothing to show: pass a camera, select, section, explode, t, step, tab, texture, color or curve_split."
        )
      else
        shown(project, payload)
      end
    end
  end

  defp shown(project, payload) do
    ref = make_ref()
    payload = if project.area, do: Map.put(payload, "area", project.area.id), else: payload
    Chat.broadcast(Clay.Project.screen_key(project), {:show_user, payload, self(), ref})

    case acks(ref, @wait_ms, {0, 0}) do
      {0, stayed} when stayed > 0 ->
        text("The view stayed where it was. Say where to look in your reply.")

      {0, 0} ->
        error("Nobody has #{project.title} open in Clay right now, so nothing was shown.")

      _ ->
        tab = if payload["tab"], do: " The tab switches unless they are typing.", else: ""
        text("Shown on the user's screen: #{describe(payload)}.#{tab}")
    end
  end

  defp acks(ref, wait, n) do
    receive do
      {:shown, ^ref} -> acks(ref, @more_ms, {elem(n, 0) + 1, elem(n, 1)})
      {:stayed, ^ref} -> acks(ref, @more_ms, {elem(n, 0), elem(n, 1) + 1})
    after
      wait -> n
    end
  end

  defp draft_view(%{area: nil}, _args), do: :ok

  defp draft_view(_project, args) do
    if Enum.any?(~w(step tab texture color curve_split), &Map.has_key?(args, &1)),
      do:
        error(
          "A draft is read-only. Use camera, select, section, explode or t to show it. step, tab, texture, color and curve_split are for Main."
        ),
      else: :ok
  end

  defp camera(args, fit) do
    {az, el} =
      case Tools.view_camera(args["view"]) do
        {az, el, _ortho} -> {az, el}
        nil -> {num(args["azimuth"]), num(args["elevation"])}
      end

    camera =
      %{
        "azimuth" => az,
        "elevation" => el,
        "distance" => positive(args["distance"]),
        "size" => positive(args["size"]),
        "center" => if(match?([_, _, _], args["center"]), do: args["center"]),
        "fit" => if(fit != [], do: fit)
      }
      |> Map.reject(fn {_k, v} -> is_nil(v) end)

    if camera != %{}, do: camera
  end

  defp section(_project, nil, _fit, _t), do: {:ok, nil}
  defp section(_project, false, _fit, _t), do: {:ok, false}

  defp section(project, %{} = s, fit, t) do
    case Tools.section_plane(project, s, if(fit == [], do: nil, else: fit), t) do
      {:ok, plane} -> {:ok, plane}
      {:error, msg} -> error(msg)
    end
  end

  defp section(_project, _other, _fit, _t),
    do: error(~s|section is {"axis", "offset", "keep"} or false.|)

  # A guide step plays on the Assemble tab, so it opens it unless another tab was asked for.
  defp step_and_tab(project, scene, step, tab) do
    cond do
      tab not in [nil | @tabs] ->
        error("tab is one of #{Enum.join(@tabs, ", ")}.")

      (tab == "assemble" or step != nil) and not Guide.applies?(scene) ->
        error(
          "The Assemble tab is only there for an assembly (two or more parts, hardware or a joint)."
        )

      step == nil ->
        {:ok, nil, tab}

      not is_integer(step) or step < 1 ->
        error("step is a step number, from 1.")

      true ->
        case Guide.load(project) do
          nil -> error("There is no assembly guide yet: make it with `guide` first.")
          %{"steps" => steps} -> {:ok, min(step, max(length(steps), 1)), tab || "assemble"}
        end
    end
  end

  # Texture, Colors and Curve split each close the others, so only one opens at a time.
  defp one_panel(args) do
    case Enum.filter(~w(texture color curve_split), &is_map(args[&1])) do
      [_, _ | _] = open -> error("Open one panel at a time, not #{Enum.join(open, " and ")}.")
      _ -> :ok
    end
  end

  # The Texture panel: a part and texture params the plugin would take, or false to close it.
  defp texture(_scene, nil), do: {:ok, nil}
  defp texture(_scene, false), do: {:ok, false}

  defp texture(scene, %{"object" => id} = t) when is_binary(id) do
    params = t["params"] || %{}

    cond do
      not Clay.Texture.available?() ->
        error("The texture plugin isn't installed.")

      not match?(%{role: "part"}, Scene.get(scene, id)) ->
        error("texture.object must be a part. Parts: #{parts(scene)}")

      not is_map(params) ->
        error("texture.params is an object of texture plugin params.")

      true ->
        case Clay.Plugins.Schema.cast(Clay.Plugins.get("texture")["params"], params) do
          {:ok, _} -> {:ok, %{"object" => id, "params" => params}}
          {:error, errors} -> error("texture.params: " <> Enum.join(errors, "; "))
        end
    end
  end

  defp texture(_scene, _),
    do: error(~s|texture is {"object": "<part id>", "params": {...}} or false.|)

  # Colors: a part and the paint strokes to propose, or false to close it.
  defp color(_project, _scene, nil), do: {:ok, nil}
  defp color(_project, _scene, false), do: {:ok, false}

  defp color(project, scene, %{"object" => id} = c) when is_binary(id) do
    with true <- Clay.Coloring.available?() || error("The print extras plugin isn't installed."),
         %Clay.Scene.Object{role: "part"} = o <-
           Scene.get(scene, id) || error("color.object must be a part. Parts: #{parts(scene)}"),
         :ok <- rendered(project, o, "paint"),
         {:ok, strokes} <- color_strokes(o, c["strokes"]) do
      {:ok, %{"object" => id, "strokes" => strokes}}
    else
      %Clay.Scene.Object{} -> error("color.object must be a part. Parts: #{parts(scene)}")
      other -> other
    end
  end

  defp color(_project, _scene, _),
    do: error(~s|color is {"object": "<part id>", "strokes": [...]} or false.|)

  # Curve split: a part and curve_split params, checked as the plugin would, or false. The
  # page gets the params as the manifest casts them, only the ones given.
  defp curve_split(_project, _scene, nil), do: {:ok, nil}
  defp curve_split(_project, _scene, false), do: {:ok, false}

  defp curve_split(project, scene, %{"object" => id} = c) when is_binary(id) do
    params = c["params"] || %{}

    with true <- Clay.CurveSplit.available?() || error("The curve split plugin isn't installed."),
         %Clay.Scene.Object{role: "part"} = o <-
           Scene.get(scene, id) ||
             error("curve_split.object must be a part. Parts: #{parts(scene)}"),
         :ok <- rendered(project, o, "split"),
         true <-
           is_map(params) ||
             error("curve_split.params is an object of curve_split plugin params.") do
      case Clay.Plugins.Schema.cast(Clay.Plugins.get("curve_split")["params"], params) do
        {:ok, cast} -> {:ok, %{"object" => id, "params" => Map.take(cast, Map.keys(params))}}
        {:error, errors} -> error("curve_split.params: " <> Enum.join(errors, "; "))
      end
    else
      %Clay.Scene.Object{} -> error("curve_split.object must be a part. Parts: #{parts(scene)}")
      other -> other
    end
  end

  defp curve_split(_project, _scene, _),
    do: error(~s|curve_split is {"object": "<part id>", "params": {...}} or false.|)

  # The page opens Colors and Curve split only on a part with a render, as it says.
  defp rendered(project, o, verb) do
    if File.regular?(Clay.Assembly.stl_path(project, o.id)),
      do: :ok,
      else: error("#{o.name} hasn't rendered yet: #{verb} it once it has.")
  end

  defp color_strokes(_o, nil), do: {:ok, nil}

  defp color_strokes(o, strokes) do
    case Clay.Coloring.strokes(Clay.Coloring.base(o), strokes) do
      {:ok, strokes} -> {:ok, strokes}
      {:error, errors} -> error("color.strokes: " <> Enum.join(errors, "; "))
    end
  end

  defp parts(scene),
    do: scene.objects |> Enum.filter(&(&1.role == "part")) |> Enum.map_join(", ", & &1.id)

  defp known(scene, ids) do
    case Enum.reject(ids, &Scene.get(scene, &1)) do
      [] ->
        :ok

      missing ->
        error(
          "No object #{Enum.join(missing, ", ")}. Objects: #{Enum.map_join(scene.objects, ", ", & &1.id)}"
        )
    end
  end

  defp describe(payload) do
    [
      camera_words(payload["camera"]),
      Map.has_key?(payload, "select") &&
        ((payload["select"] && "selected #{payload["select"]}") || "selection cleared"),
      section_words(payload["section"]),
      payload["explode"] && "exploded #{payload["explode"]}",
      payload["t"] && "motion at t = #{payload["t"]}",
      payload["step"] && "guide step #{payload["step"]}",
      texture_words(payload["texture"]),
      color_words(payload["color"]),
      curve_split_words(payload["curve_split"]),
      payload["tab"] &&
        "the #{String.capitalize(payload["tab"])} #{if payload["tab"] in ~w(print laser), do: "sheet", else: "tab"}"
    ]
    |> Enum.filter(&is_binary/1)
    |> Enum.join("; ")
  end

  defp texture_words(false), do: "the Texture panel closed"

  defp texture_words(%{"object" => id, "params" => p}),
    do: "the Texture panel open on #{id}#{if p["pattern"], do: " with #{p["pattern"]}"}"

  defp texture_words(_), do: nil

  defp color_words(false), do: "Colors closed"
  defp color_words(%{"object" => id, "strokes" => nil}), do: "Colors open on #{id}"

  defp color_words(%{"object" => id, "strokes" => strokes}),
    do:
      "Colors open on #{id} with #{length(strokes)} proposed #{if length(strokes) == 1, do: "stroke", else: "strokes"}, not applied yet"

  defp color_words(_), do: nil

  defp curve_split_words(false), do: "Curve split closed"

  defp curve_split_words(%{"object" => id, "params" => p}) do
    marked =
      cond do
        is_list(p["curve"]) and p["curve"] != [] -> " with the curve drawn"
        is_list(p["seeds"]) and p["seeds"] != [] -> " with the piece marked"
        true -> ""
      end

    "Curve split open on #{id}#{marked}, not cut yet"
  end

  defp curve_split_words(_), do: nil

  defp camera_words(nil), do: nil

  defp camera_words(c) do
    [
      c["azimuth"] && "azimuth #{c["azimuth"]}°",
      c["elevation"] && "elevation #{c["elevation"]}°",
      c["distance"] && "#{c["distance"]} mm away",
      c["size"] && "#{c["size"]} mm across",
      c["center"] && "at (#{Enum.join(c["center"], ", ")})",
      c["fit"] && "framing #{Enum.join(c["fit"], ", ")}"
    ]
    |> Enum.filter(&is_binary/1)
    |> Enum.join(", ")
    |> then(&"camera #{&1}")
  end

  defp section_words(false), do: "section off"
  defp section_words(nil), do: nil

  defp section_words(%{"axis" => axis, "offset" => offset, "keep" => keep}),
    do: "section #{axis} = #{offset} mm, keeping #{keep}"

  defp list(ids) when is_list(ids), do: Enum.filter(ids, &is_binary/1)
  defp list(_), do: []

  defp blank(""), do: nil
  defp blank(v) when is_binary(v), do: v
  defp blank(_), do: nil

  defp num(v) when is_number(v), do: v
  defp num(_), do: nil

  defp positive(v) when is_number(v) and v > 0, do: v
  defp positive(_), do: nil

  defp clamp(nil), do: nil
  defp clamp(v), do: v |> max(0) |> min(1)
end
