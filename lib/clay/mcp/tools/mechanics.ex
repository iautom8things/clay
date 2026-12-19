defmodule Clay.MCP.Tools.Mechanics do
  @moduledoc """
  The mechanics tools (docs/ASSEMBLY.md 3.6): `joint` records how two pieces
  connect and what that joint promises; `check_assembly` tries to put the
  assembly together and says what doesn't hold, move or fit, with pictures.
  """

  @behaviour Clay.MCP.ToolGroup

  import Clay.MCP.ToolGroup

  alias Clay.{Mechanics, Project, Scene}
  alias Clay.Mechanics.{Joints, Pictures, Text}
  alias Clay.Scene.Joint

  @vector %{type: "array", items: %{type: "number"}, minItems: 3, maxItems: 3}
  @json_args ~w(hardware axis origin travel flex objects pitch)

  @impl Clay.MCP.ToolGroup
  def definitions do
    [
      tool(
        "joint",
        """
        Record how two pieces connect, or remove a joint. Every part needs a joint that says how it is held (it is the joint's `a`, or either side of a glue/screw/press/snap/magnet joint), and every joint needs a `purpose`: one plain sentence of what it does and how, which the assembly guide shows. `a` is the piece that moves or is put on, `b` what it goes on (b may be context).
        Types: glue, screw (hardware: screws plus nuts/inserts), press (flex for grip fins or crush ribs), snap (flex), magnet (hardware), rests (held by gravity only), slide (axis, travel), hinge (axis, origin, travel), detent (flex: holds a slide or hinge at rest), spring (hardware: a spring_compression, or flex: a printed spring), flexure (flex: a living hinge, printed spring or bistable switch inside one part a; b optional; a living hinge needs axis, origin, travel in degrees), thread (a printed thread, a jar's cap: axis the way a screws on, origin on the thread's axis, pitch mm a turn, travel [0, degrees] it turns to come off; a gets a motion path that unscrews it).
        The check holds every joint to its geometry: a snap needs its catch modelled (pulling a off b runs into the hook); magnets must face within 1 mm of what they pull on, with a lip or pocket holding a sideways; glue needs contact, a press fit no play.
        axis and origin are in a's own frame; a slide without axis takes a's motion path direction, travel defaults from the path; on a snap or detent, axis is the way a goes on b (optional: Clay finds it). A slide or hinge whose a has no motion path gets one played from the joint, so look with t, the viewer and the guide show it moving. retained_by: what holds a slide or hinge at rest: a detent/snap/magnet joint on the same a, or gravity, friction, none.
        flex: {body, kind?, repeat?, cycles?} says what bends: body is a or b (or a part glued, screwed or pressed to one); kind by type: snap cantilever (default), annular, clip, torsion; detent cantilever, annular, torsion; press fins, crush_ribs; spring spring; flexure living_hinge, spring, bistable. Clay measures the sizes from the meshes; length, thickness, width, deflection, axis, bend and the angles are optional hints, reported when they disagree. A printed spring may say its layout (serpentine, cantilever, fixed_guided, spiral, coil) and, for a spiral, theta in degrees; origin on a spring or flexure says where the spring is.
        Snap pins and clips are connectors: record one snap joint per part a connector clicks into, with the connector as flex body: the pin into its first part (a: pin, b: part) and each other part onto the pin (a: part, b: pin). A snap whose flex body is neither a nor b is refused.
        Creates or replaces joint `id` with all fields given at once. Returns every joint and a picture.
        """,
        %{
          id: %{type: "string", description: "Joint id, [a-z0-9_]+, e.g. tray_slide."},
          type: %{type: "string", enum: Joint.types()},
          a: %{type: "string", description: "The piece that moves or is put on."},
          b: %{type: "string", description: "What it goes on (a part, or context)."},
          purpose: %{type: "string", description: "One sentence: what it does and how."},
          hardware: %{
            type: "array",
            items: %{type: "string"},
            description:
              "screw, magnet, spring (optional for press, hinge): hardware object ids, the screws with their inserts or nuts."
          },
          axis:
            Map.put(
              @vector,
              :description,
              "Direction in a's own frame (slide, hinge, spring, press; snap, detent, thread: the way a goes on b; flexure: the hinge line)."
            ),
          origin:
            Map.put(
              @vector,
              :description,
              "hinge, flexure, thread: a point on its axis; spring: a point on the printed spring. a's own frame."
            ),
          travel: %{
            type: "array",
            items: %{type: "number"},
            minItems: 2,
            maxItems: 2,
            description:
              "slide, hinge, spring, flexure: [min, max] mm (degrees for a hinge or living hinge) from rest. thread: [0, degrees] it turns to come off."
          },
          pitch: %{
            type: "number",
            description: "thread only: mm it climbs per turn; negative for a left-hand thread."
          },
          removable: %{
            type: "boolean",
            description:
              "slide, hinge, rests only: a comes off past the end of travel. A screw joint that comes apart isn't removable."
          },
          retained_by: %{
            type: "string",
            description:
              "slide, hinge only: what holds a at rest: joint id, gravity, friction or none. Gravity and friction produce advisory findings; report them once without requiring acceptance before export."
          },
          flex: %{
            type: "object",
            description:
              "snap, detent, press, spring, flexure: what bends. Clay measures the sizes; give body, and kind when it isn't a cantilever.",
            properties: %{
              body: %{
                type: "string",
                description:
                  "The object that bends: a or b, or a part glued, screwed or pressed to one. For a snap pin or clip, the connector itself."
              },
              kind: %{
                type: "string",
                enum:
                  ~w(cantilever annular clip torsion fins crush_ribs living_hinge spring bistable),
                description:
                  "snap: cantilever (default), annular, clip, torsion; detent: cantilever, annular, torsion; press: fins, crush_ribs; spring: spring; flexure: living_hinge, spring, bistable."
              },
              repeat: %{
                type: "boolean",
                description:
                  "Meant to come apart and go back (default true for detent, flexure, spring; false for a snap that clicks once)."
              },
              cycles: %{
                type: "integer",
                description:
                  "How many flexes it must survive, for what cycles (detents, ratchets, hinges, springs)."
              },
              length: %{type: "number", description: "Hint: root to catch, mm."},
              thickness: %{type: "number", description: "Hint: at the root, mm."},
              width: %{type: "number", description: "Hint: across the beam, mm."},
              deflection: %{type: "number", description: "Hint: how far the catch bends, mm."},
              axis:
                Map.put(
                  @vector,
                  :description,
                  "Hint: the beam's axis, root to tip, the body's own frame. Clay tries it as the insertion axis."
                ),
              bend: Map.put(@vector, :description, "Hint: the way the catch moves to release."),
              lead_angle: %{type: "number", description: "Hint: entry ramp, degrees."},
              return_angle: %{type: "number", description: "Hint: retaining face, degrees."},
              material: %{
                type: "string",
                enum: ["pla", "pla_matte", "petg", "abs"],
                description:
                  "Leave out: it is checked in what its body prints in (print.material, default pla). The user prints PLA; another material only when they choose it."
              }
            },
            required: ~w(body)
          },
          remove: %{type: "boolean", description: "Remove joint `id` instead."},
          render: %{type: "boolean", description: "Default true: return a picture of the joint."}
        },
        ~w(id)
      ),
      tool(
        "check_assembly",
        """
        Try to put the assembly together, as Clay sees it from the joints and the geometry: what holds each piece in every direction (at rest, with each moving joint half way and at its end, with each removable piece out), whether moving parts move clear and stay put, whether snaps and detents flex within the material's limits, whether screws grip, and an order it can be assembled in. Run it after every change to a joined or moving part, as you would check_fit, with no text before it. Returns the problems with fixes, the joints' status, the assembly order, and pictures.
        """,
        %{
          objects: %{
            type: "array",
            items: %{type: "string"},
            description:
              "Only probe the pieces holding these ids (faster); moving joints, flex and the order still cover everything."
          },
          sequence: %{type: "boolean", description: "Default true: also find the assembly order."}
        }
      )
    ]
  end

  @impl Clay.MCP.ToolGroup
  def run(name, args, project), do: do_run(name, decode(args), project)

  defp do_run("joint", %{"remove" => true, "id" => id} = args, project) do
    case Joints.remove(project, id) do
      :ok -> joints_result(project, "Removed joint #{id}.", nil, args)
      {:error, msg} -> error(msg)
    end
  end

  defp do_run("joint", %{"id" => _} = args, project) do
    attrs = Map.drop(args, ~w(remove render project))

    case Joints.put(project, attrs) do
      {:ok, joint} ->
        moved = Joints.ensure_motion(project, joint)
        scene = Scene.load(project)

        joints_result(
          project,
          Enum.join(
            Enum.reject(
              ["Joint #{joint["id"]}: #{Joints.words(joint, scene)}.", moved],
              &(&1 in [nil, ""])
            ),
            " "
          ),
          joint,
          args
        )

      {:error, msg} ->
        error(msg)
    end
  end

  defp do_run("check_assembly", args, project) do
    opts =
      [sequence: args["sequence"] != false]
      |> then(
        &if(is_list(args["objects"]), do: Keyword.put(&1, :objects, args["objects"]), else: &1)
      )

    with {:ok, report} <- Mechanics.check(project, opts) do
      scene = Scene.load(project)
      text = Text.check(project.slug, report)

      pictures =
        for %{"image" => rel} <- report["issues"] || [],
            is_binary(rel),
            path = Path.join(project.dir, rel),
            File.regular?(path),
            do: image(path)

      overview = Project.path(project, "out/mechanics/overview.png")

      overview =
        case Pictures.overview(project, scene, report, overview) do
          {:ok, path} -> [image(path)]
          _ -> []
        end

      ok([%{type: "text", text: text <> timing(report)} | pictures ++ overview])
      |> Map.put(
        :check,
        Map.put(Clay.Workpad.assembly_check(report), "replay_url", report["replay_url"])
      )
    else
      {:error, msg} -> error(msg)
    end
  end

  defp do_run(_name, _args, _project), do: error("joint needs an id")

  defp joints_result(project, head, joint, args) do
    scene = Scene.load(project)
    lines = Joints.describe(scene)

    unheld =
      case Joints.unheld(scene) do
        [] ->
          nil

        list ->
          "Not held by any joint: " <>
            Enum.map_join(list, ", ", fn {id, role} -> "#{id} (#{role})" end) <> "."
      end

    text =
      [
        head,
        "Joints (#{length(lines)}): " <>
          if(lines == [], do: "none.", else: Enum.join(lines, "; ") <> "."),
        unheld,
        "Run check_assembly when the joints are in."
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.join("\n")

    picture =
      if joint && args["render"] != false do
        out = Project.path(project, "out/looks/joint_#{joint["id"]}.png")

        case Pictures.joint(project, scene, Joint.resolve(joint, scene.objects), out) do
          {:ok, path} -> [image(path)]
          _ -> []
        end
      else
        []
      end

    ok([%{type: "text", text: text} | picture])
  end

  defp timing(%{"cached" => true, "at" => at}), do: "\n(nothing changed since the check at #{at})"
  defp timing(%{"timings" => %{"total_s" => s}}) when is_number(s), do: "\n(checked in #{s} s)"
  defp timing(_), do: ""

  # Some models send arrays and objects as JSON strings.
  defp decode(args) do
    Map.new(args, fn
      {k, v} when k in @json_args and is_binary(v) ->
        case Jason.decode(v) do
          {:ok, decoded} -> {k, decoded}
          _ -> {k, v}
        end

      pair ->
        pair
    end)
  end
end
