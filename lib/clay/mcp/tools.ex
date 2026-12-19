defmodule Clay.MCP.Tools do
  @moduledoc """
  Tools exposed over MCP. The project comes from the URL (`/mcp/:slug`) or the
  `project` argument on an unbound local URL. A bound URL cannot be overridden.
  Hosted mode requires a bound project and omits `project` from schemas.

  The hosted worker offers a profile of the tools (`worker_profile/0`), on its
  own project with a `Clay.MCP.WorkerActor`: not the ones that act on
  control's screen, read uploads that don't reach the worker, need the export
  image or list other projects.

  Scene tools follow docs/SCENES.md. Every tool that changes the scene renders
  it and returns a look, so the agent sees the result of each change.
  """

  alias Clay.{Assembly, Chat, Cli, History, Pipeline, Project, Projects, Scene, Studio}
  alias Clay.Assembly.Sources
  alias Clay.{Hardware, Mechanics, Templates, Tracing}
  alias Clay.Agent.Seen
  alias Clay.MCP.{DraftCalls, LocalActor, WorkerActor}
  alias Clay.Mechanics.Joints
  alias Clay.Scene.{Math, Object, Volume}

  @project_arg %{
    type: "string",
    description: "Project slug. Optional when the server URL names the project."
  }
  @vec3 %{type: "array", items: %{type: "number"}, minItems: 3, maxItems: 3}
  @ids %{type: "array", items: %{type: "string"}}

  @transform %{
    type: "object",
    description:
      ~s|Pose in the parent's frame, or in the anchor's frame when `anchor` is set: {"translate": [x, y, z], "rotate": [rx, ry, rz]}, mm and degrees, applied like OpenSCAD translate(t) rotate(r). Missing keys are 0.|,
    properties: %{translate: @vec3, rotate: @vec3}
  }

  @source %{
    type: "object",
    description: """
    Where the geometry comes from, one of:
    {"type": "scad", "file": "holder.scad", "defines": {}}: an OpenSCAD file in the project (write it first, or pass `code`).
    {"type": "library", "name": "tape_measure", "params": {"width": 80}}: a ready parametric model; see `library`.
    {"type": "primitive", "shape": "box", "size": [x, y, z]}, {"type": "primitive", "shape": "cylinder", "d": 30, "h": 50} or {"type": "primitive", "shape": "sphere", "d": 20}: boxes and cylinders are centred in XY and sit on z = 0.
    {"type": "mesh", "file": ".clay/media/123_drill.usdz"}: a scan or mesh in the project. STL is used as is (mm, Z up); .usdz, .obj, .ply, .glb and .3mf are converted to mm, Z up, sitting on z = 0.
    {"type": "hardware", "item": "m3_shcs", "length": 12, "params": {}}: a catalog screw, insert, nut, magnet, pin, bearing or spring (role hardware; add_hardware is the easy way, see hardware_catalog).\
    """,
    properties: %{
      type: %{type: "string", enum: ["scad", "library", "primitive", "mesh", "hardware"]},
      item: %{type: "string", description: "hardware: catalog item id."},
      length: %{type: "number", description: "hardware: one of the item's stock lengths, mm."},
      file: %{type: "string", description: "scad and mesh: project-relative path."},
      defines: %{
        type: "object",
        description: "scad: -D overrides, e.g. {\"part\": \"holder\"}.",
        additionalProperties: true
      },
      name: %{type: "string", description: "library: item name."},
      params: %{
        type: "object",
        description: "library: parameter values; the rest keep their defaults.",
        additionalProperties: true
      },
      shape: %{type: "string", enum: ["box", "cylinder", "sphere"]},
      size: @vec3,
      d: %{type: "number"},
      h: %{type: "number"}
    }
  }

  # Uploads under .clay/media don't reach the hosted worker.
  @worker_source update_in(
                   @source.description,
                   &String.replace(&1, ".clay/media/123_drill.usdz", "drill.stl")
                 )

  @presets %{
    "lift" => {2, 1},
    "slide_x" => {0, 1},
    "slide_-x" => {0, -1},
    "slide_y" => {1, 1},
    "slide_-y" => {1, -1}
  }

  @keyframes %{
    type: "array",
    items: %{type: "object", properties: %{translate: @vec3, rotate: @vec3}}
  }

  @motion %{
    description:
      ~s|How the object comes out, as keyframes in its own frame: {"path": [{"translate": [0, 0, 95]}]}. t = 0 is the seated pose; keyframe i of n is reached at t = i/n. Or a preset name: "lift", "slide_x", "slide_-x", "slide_y", "slide_-y" (see set_motion). "none" or null removes it.|,
    anyOf: [
      %{type: "string", enum: Enum.sort(Map.keys(@presets)) ++ ["none"]},
      %{type: "object", properties: %{path: @keyframes}, required: ["path"]},
      %{type: "null"}
    ]
  }

  # Template parts declare what they carve as a top-level `holds = [...]` list,
  # which isn't a slider, so set_params and variants handle it themselves.

  # A traced tool's shape, for the parallax taken out of its outline (docs/TRACING.md).
  @outline_sides ["straight", "round", "uneven"]

  @render_arg %{
    type: "boolean",
    description:
      "Default true: render and return a look. Pass false on all but the last of several edits in a row."
  }

  @object_props %{
    name: %{type: "string", description: "Human label, e.g. \"25 ft tape measure\"."},
    role: %{
      type: "string",
      enum: Object.roles(),
      description:
        "part: made: printed, or laser cut when it has `laser`. fixture: an object a part holds; never printed; its shape plus clearance, swept along its motion, is the part's negative space. context: wall, plywood, cleat rail; parts must clear it. reference: scan ghost. hardware: a bought screw, insert, nut, magnet, pin, bearing or spring from the catalog; never printed; carves its holes in the parts named in `holes`. volume: a hole, block or marked print/support area on its parent part (see `volume`); never printed on its own."
    },
    volume: %{
      type: "object",
      description:
        ~s|Volumes only (role volume, parent = the part): what this primitive does to its part. {"kind": "carve"} cuts it out. Clay applies it after the part renders, on any part, and it stays when the .scad is rewritten. "fit": "press", "slip" or "free" grows a carve by the user's measured fit; without it a carve is exact. Magnets, pins, inserts and screws are add_hardware, not carves. {"kind": "add"} joins it, keeping open the pockets and holes the part's code cuts with clay_negative and clay_holes(). It fills any other hole it covers: one cut by hand, or any hole in a mesh or plugin-made part. {"kind": "settings", "settings": {"wall_loops": 6, "sparse_infill_density": 30, "sparse_infill_pattern": "gyroid", "top_shell_layers": 6, "bottom_shell_layers": 5}} exports a Bambu Studio modifier volume that prints that region differently. {"kind": "supports"} forces support there (support_enforcer) and {"kind": "no_supports"} blocks support there (support_blocker).|,
      properties: %{
        kind: %{type: "string", enum: Volume.kinds()},
        fit: %{
          type: ["string", "null"],
          enum: Volume.fits() ++ [nil],
          description: "Carves only; null cuts it exact again."
        },
        settings: %{
          type: ["object", "null"],
          description:
            "Settings volumes only: one or more of wall_loops (1-20), sparse_infill_density (0-100), sparse_infill_pattern, top_shell_layers (0-30), bottom_shell_layers (0-30). Pass null for a key to clear it."
        }
      }
    },
    code: %{
      type: "string",
      description:
        "scad only: the full OpenSCAD source. Written to source.file (default <id>.scad) before rendering, replacing that file."
    },
    parent: %{
      type: "string",
      description:
        "Id of the object this one is pinned to; it moves with it. Omit or null for the world."
    },
    anchor: %{
      type: "string",
      description:
        "Name of an anchor the parent publishes with clay_anchor (see `scene`). The transform is then relative to it."
    },
    at: %{
      type: "string",
      description:
        ~s|One of this object's own anchors that sits exactly on the parent's `anchor` (a mate), e.g. a holder's "seat" on a rail's "seat". The mate holds when a slider moves that anchor. `transform` offsets it from there; null removes it.|
    },
    transform: @transform,
    clearance: %{
      type: "number",
      description: "Fixtures: gap in mm between it and any part built around it. Default 0.4."
    },
    motion: @motion,
    color: %{
      type: "string",
      description: "Hex colour like #60a5fa. The role picks one by default."
    },
    visible: %{type: "boolean", description: "false hides it in the viewer and in looks."},
    holes: %{
      type: "object",
      description:
        ~s|Hardware only: {part_id: feature} for each part it passes through or sits in, e.g. {"lid": "counterbore", "box": "insert"}; features are listed by hardware_catalog. The part carves them with clay_holes().|
    },
    tolerance: %{
      type: "number",
      description: "Hardware only: mm added to every hole diameter it carves (-0.3 to 0.5)."
    },
    print: %{
      type: "object",
      description:
        ~s|Parts only: {"rotate": [rx, ry, rz], "plate": "name", "material": "pla", "test": false}. rotate is the print orientation (teardrops and the 3MF use it); test marks a test coupon, printed first and left out of the assembly.|,
      properties: %{
        rotate: @vec3,
        plate: %{type: "string"},
        material: %{type: "string", enum: ["pla", "pla_matte", "petg", "abs"]},
        test: %{type: "boolean"}
      }
    },
    laser: %{
      type: "object",
      description:
        ~s|Parts only, instead of print: the part is laser cut from a sheet, {"material": "basswood_3", "sheet": "name", "test": false}. Its .scad draws 2D on layers: clay_cut() (the material that stays; every outline is cut), clay_engrave() (filled areas burned in), clay_score() (outlines traced lightly). laser_materials lists the materials; sheet groups parts on one sheet; test marks a test cut, cut first. null makes it printed again.|,
      properties: %{
        material: %{type: "string"},
        sheet: %{type: "string"},
        test: %{type: "boolean"}
      }
    },
    render: @render_arg
  }

  @view_names ~w(iso front back left right top bottom)
  @default_views ["iso", "front", "right", "top"]
  # The named views' cameras as Clay.Assembly.Look draws them: {azimuth, elevation, ortho}.
  @view_cameras %{
    "iso" => {-60, 30, false},
    "front" => {-90, 0, true},
    "back" => {90, 0, true},
    "right" => {0, 0, true},
    "left" => {180, 0, true},
    "top" => {-90, 90, true},
    "bottom" => {-90, -90, true}
  }

  @negative_hint """
  Negative space: in a part's .scad, `include <.clay/clay.scad>`, then `difference() { body(); clay_negative("tape"); }` \
  cuts the fixture grown by its clearance and swept along its motion, in the part's own frame. \
  `clay_anchor("pocket", [x, y, z], [rx, ry, rz]);` publishes a frame you can pin objects to. \
  A volume (role volume) is not a negative: it carves a plain primitive with no clearance, sweep or clay_ call. \
  clay_negative stays the way to carve what a part holds, and add_hardware the way to hole a part for a magnet, pin, insert or screw.\
  """

  @look_props %{
    views: %{type: "array", items: %{type: "string", enum: @view_names}},
    azimuth: %{type: "number"},
    elevation: %{type: "number"},
    ortho: %{
      type: "boolean",
      description:
        "With azimuth and elevation: draw without perspective, as the named views do. Best for close-ups and sections, where perspective turns the walls behind a cut into bands."
    },
    fit: Map.put(@ids, :description, "Frame these objects. Default: everything visible."),
    zoom: %{
      type: "number",
      description:
        "Greater than 1 moves the camera in, about the middle of what `fit` frames. Default 1."
    },
    center: Map.put(@vec3, :description, "World point [x, y, z] to aim every view at."),
    size: %{
      type: "number",
      description:
        "mm across the view at `center` (the shorter side of each panel), e.g. 30 for a close-up."
    },
    section: %{
      type: "object",
      description:
        ~s|Cut the scene with a plane: {"axis": "x", "offset": 12, "keep": "below"}. offset is in mm, a world coordinate unless `in` names an object, whose own frame it then uses (a part's .scad coordinates); it defaults to the middle of the framed objects. keep "below" keeps the side with smaller coordinates.|,
      properties: %{
        axis: %{type: "string", enum: ["x", "y", "z"]},
        offset: %{type: "number"},
        keep: %{type: "string", enum: ["below", "above"]},
        in: %{type: "string", description: "Object id whose frame `offset` is in."}
      }
    },
    highlight: Map.put(@ids, :description, "Objects to draw in the highlight colour."),
    hide: Map.put(@ids, :description, "Objects to leave out."),
    t: %{
      type: "number",
      description: "0 to 1 along every motion path: 0 is seated, 1 is fully out. Default 0."
    },
    explode: %{
      type: "number",
      description:
        "Spread things apart like the viewer's Explode, e.g. 0.5: each object moves away from its parent (roots from the middle of the scene) by that fraction of its distance plus a fixed push, and a fixture with a removal path slides out along it."
    }
  }

  # Tool groups in modules of their own (Clay.MCP.ToolGroup).
  @groups [
    Clay.MCP.Tools.Export,
    Clay.MCP.Tools.Hardware,
    Clay.MCP.Tools.Guide,
    Clay.MCP.Tools.Mechanics,
    Clay.MCP.Tools.View,
    Clay.MCP.Tools.Laser,
    Clay.MCP.Tools.Workpad,
    Clay.MCP.Tools.Drafts,
    Clay.MCP.Tools.Comparisons,
    Clay.MCP.Tools.Plugins
  ]

  # Left out on the worker: list_projects and list_comparisons need Repo; show_image and show_user
  # act on control's screen; mat, trace, add_traced and build_reference read
  # uploads that don't reach it; the exports need the export image; variants
  # pictures question cards, and hosted questions are text.
  @not_on_worker ~w(open_draft list_drafts copy_objects discard_draft list_comparisons take_proposal list_projects show_image show_user mat trace add_traced build_reference export_print reprint_connector export_guide export_laser variants post_note draw_sheet)

  def definitions do
    definitions = all_definitions(:local)

    if Application.get_env(:clay, :hosted, false),
      do:
        definitions
        |> Enum.reject(
          &(&1.name in ~w(post_note draw_sheet open_draft list_drafts copy_objects discard_draft list_comparisons take_proposal))
        )
        |> Enum.map(&without_project/1),
      else: Enum.map(definitions, &DraftCalls.with_draft_arg/1)
  end

  @doc """
  The hosted worker's tools, with no `project` argument, in its wording: no
  tool it leaves out, no picture card and no upload under .clay/media.
  """
  def definitions(:worker) do
    for tool <- all_definitions(:worker),
        tool.name not in @not_on_worker,
        do: without_project(tool)
  end

  @doc "The names of the tools the hosted worker offers."
  def worker_profile, do: Enum.map(definitions(:worker), & &1.name)

  defp all_definitions(variant),
    do: own_definitions(variant) ++ Enum.flat_map(@groups, & &1.definitions())

  defp without_project(tool),
    do: update_in(tool.inputSchema.properties, &Map.delete(&1, :project))

  @doc "`look`'s argument schemas, for tools that take the same ones."
  def look_props, do: @look_props

  @doc "A named view's camera as `look` draws it: `{azimuth, elevation, ortho}`, or nil."
  def view_camera(name), do: @view_cameras[name]

  @doc "`look`'s `section` argument as a world plane `%{axis, offset, keep}` (`in` resolved)."
  def section_plane(project, section, fit, t), do: section(project, section, fit, t)

  defp own_definitions(variant) do
    [
      tool("list_projects", "List Clay projects in the workspace.", %{}),
      tool(
        "project_status",
        "Short overview of a project: the scene's objects, last render, reference scan, photos and running jobs. Use `scene` for poses, sizes, anchors and parameters.",
        %{}
      ),
      tool(
        "scene",
        """
        The scene tree: every object's id, role, parent and anchor, transform, clearance, motion and source, its size and world bounding box, the anchors it publishes, the fixtures a part cuts, and the parameters of scad objects. Call it first, and again after structural changes.
        Units are mm and degrees, Z up, the print bed is z = 0.\
        """,
        %{}
      ),
      tool(
        "add_object",
        """
        Add an object to the scene, render, and return a look with it highlighted.
        Model what a part holds as a fixture (a library item, a primitive, a scan mesh, or a quick scad), place it where it rests, then give it a removal motion. Build the part around it with clay_negative.
        For a new part, write its .scad with your file tools first, or pass `code`. Part files start with `include <.clay/clay.scad>` to use clay_negative(id) and clay_anchor(name, at, rot).
        Always pass `role` and `source` for a new object, even with `code`: for example `source: {type: "scad", file: "part.scad"}`. Wait for creation to succeed before calling tools that use the new id.
        To place an object on a part, set `parent` and an `anchor` the part publishes; it then follows the part's parameters.
        To duplicate an object, pass `copy` instead of role and source: the same source, settings and pin, set beside it unless you pass `transform`.\
        """,
        Map.merge(@object_props, %{
          source: source(variant),
          id: %{type: "string", description: "New unique id, [a-z0-9_]+, e.g. \"tape\"."},
          copy: %{
            type: "string",
            description:
              "Id of an object to duplicate; the other fields you pass change the copy."
          }
        }),
        ["id"]
      ),
      tool(
        "update_object",
        """
        Change an object, then render and return a look. Only the fields you pass change:
        transform keys you pass replace those keys ({"translate": [0, 0, 5]} keeps the rotation);
        source fields merge into the current source, and library params and scad defines merge key by key; a new source type replaces it;
        `code` rewrites a scad object's file; `motion` takes a path, a preset name, or null.\
        """,
        Map.merge(@object_props, %{
          source: source(variant),
          id: %{type: "string", description: "Id of the object to change."}
        }),
        ["id"]
      ),
      tool(
        "remove_object",
        "Remove an object from the scene, then render. Its files stay on disk. Its children move to its parent and keep their place in the world; a part's volumes go with it.",
        %{id: %{type: "string"}, render: @render_arg},
        ["id"]
      ),
      tool(
        "pin",
        """
        Pin an object to another (re-parent it), optionally at one of the parent's anchors, so it moves with that object and follows its parameters.
        By default it stays exactly where it is in the world. Pass `at` to mate it instead: its own anchor `at` lands exactly on the parent's anchor, e.g. a holder's "seat" onto a rail's "seat", and stays there when the object's own sliders move that anchor. Pass `transform` alone to place its origin relative to the new parent or anchor ({} puts it right on the anchor). Omit `to` to unpin it to the world.\
        """,
        %{
          id: %{type: "string", description: "Object to pin."},
          to: %{type: "string", description: "Id of the new parent. Omit to unpin."},
          anchor: %{
            type: "string",
            description: "Anchor on the new parent, e.g. \"pocket\" (see `scene`)."
          },
          at: %{
            type: "string",
            description:
              "One of this object's own anchors to land exactly on the parent's anchor (a mate), e.g. a holder's \"seat\" on a rail's \"seat\". It stays mated when the object's sliders move that anchor. `transform` then offsets it from there."
          },
          keep_world_pose: %{
            type: "boolean",
            description: "Default true. false keeps the numbers of the current transform instead."
          },
          transform: @transform,
          render: @render_arg
        },
        ["id"]
      ),
      tool(
        "set_motion",
        """
        Set how a fixture comes out of the part that holds it. The part's clay_negative is the fixture swept along this path, so the pocket always lets it out, and check_fit tests the whole path.
        Presets move along world axes by the fixture's own extent plus 10 mm: "lift" (+Z, straight up), "slide_x", "slide_-x", "slide_y", "slide_-y". `distance` overrides the length.
        Or pass `path`: keyframes {"translate", "rotate"} in the object's own frame, one after another, e.g. slide out then lift: [{"translate": [0, -60, 0]}, {"translate": [0, -60, 40]}]. "none" removes the motion.
        Renders and returns a look at t = 0.5, half way out.\
        """,
        %{
          id: %{type: "string"},
          preset: %{type: "string", enum: Enum.sort(Map.keys(@presets)) ++ ["none"]},
          distance: %{type: "number", description: "mm along the preset direction."},
          path: @keyframes,
          render: @render_arg
        },
        ["id"]
      ),
      tool(
        "look",
        """
        Your eyes: render the scene from any angle and get the picture back. Use it liberally: from underneath, a section through a pocket, a close-up of a clip, at t = 0.5 to watch a fixture come out, exploded to see how things nest.
        `views`: names (iso, front, back, left, right, top, bottom); the default is iso, front, right and top. Or give `azimuth` and `elevation` for one custom view: azimuth is degrees around Z from +X, counterclockwise seen from above (right = 0, back = 90, left = 180, front = -90); elevation is degrees above the XY plane, negative looks from below.
        `zoom` only scales about the middle of what `fit` frames. To inspect a spot, pass `center` and `size`, e.g. the "near" point from check_fit or measure and 30 mm.
        Coordinates here are world coordinates, not your .scad's: `scene` shows each object's world box, or give the section `in` an object to use its frame.
        A section keeps one side, and its cut face looks toward the side cut away. Without `views` you get two views that face it. A view you give that would miss the cut face is turned to face it, and the text says so: one from the kept side is drawn from across the cut, one along the cut plane swings 30° toward the cut face.#{if variant == :local, do: "\nThe PNG is also saved under .clay/out/looks/; pass that path to show_image to show the user."}\
        """,
        @look_props
      ),
      tool(
        "render",
        """
        Render the whole scene (every object, anchors and negative spaces), push it to the user's live viewer, and return a 4-view image with per-object stats and warnings.
        Tools that change the scene render on their own, and look, check_fit, printability and measure first re-render whatever changed, .scad files you edited with your file tools included. Call this for the stats and the overview.\
        """,
        %{}
      ),
      tool(
        "check_fit",
        """
        Check every fixture and context object against every part, every fixture against the context (a wall, the rail above), and fixtures against each other when one moves. Parts that move are checked along their own motion too. The whole motion is followed in steps of 0.5 mm, so nothing slips through a thin lip between two samples.
        For each pair: interference volume and at which t, the minimum clearance at rest and where, and a status (ok, tight, interferes; tight only for a fixture in a part). Returns an image of the problem spots when there are any. Also lists any carved fixture that stands above its part's top.
        Run it after every change that moves or reshapes something, with no text before it: the phone shows it running.\
        """,
        %{}
      ),
      tool(
        "printability",
        """
        How a part prints: overhangs, thin walls, islands, bed contact, and its expected seam plan. A missing plan or random/nearest starts need a viewing-angle check with look, then print_extras. Seam notes are plans, not measured G-code. Returns a summary, the issues with their locations, and an image. Call it with no text before it: the phone shows it running.
        A laser part gets laser_check's report instead. By default the part prints as modeled, its own frame on the bed at z = 0. To try any other print orientation, pass `rotate`; don't make a rotated copy. The part is turned like OpenSCAD rotate([rx, ry, rz]), then set on the bed at its lowest point: [0, -90, 0] stands it on its -X end, [0, 90, 0] on its +X end, [90, 0, 0] lays it on its front (-Y), [-90, 0, 0] on its back (+Y), [180, 0, 0] upside down.\
        """,
        %{
          id: %{type: "string", description: "Part id. Defaults to the only part."},
          rotate: Map.put(@vec3, :description, "Print orientation to try, in degrees.")
        }
      ),
      tool(
        "measure",
        """
        Measure in world coordinates (mm) at motion time t (default 0).
        `objects` with two ids: the smallest gap between their surfaces, or how much they overlap, plus the gap between their bounding boxes per axis.
        `objects` with one id: its world bounding box and where its anchors are.
        `points` with two [x, y, z]: the distance and dx, dy, dz.\
        """,
        %{
          objects: Map.put(@ids, :description, "One or two object ids."),
          points: %{type: "array", items: @vec3, description: "Two points."},
          t: %{type: "number"}
        }
      ),
      tool(
        "set_params",
        """
        Set parameters of a parametric object, then render. For a scad object this rewrites the defaults in its .scad (the user's sliders); for a library object it sets source params; for a primitive it sets size, d or h; for a traced outline, its thickness and its sides ("straight", "round", "uneven" or null#{if variant == :local, do: "; see add_traced"}).
        A part made from a template also takes `holds`, the list of fixture ids it carves: {"holds": ["chisel", "chisel_2"]}.
        `object` defaults to the only part.\
        """,
        %{
          values: %{
            type: "object",
            description: "Map of parameter name to new value.",
            additionalProperties: true
          },
          object: %{type: "string", description: "Object id (see `scene`)."}
        },
        ["values"]
      ),
      tool(
        "library",
        "Ready parametric models to add with add_object and source {\"type\": \"library\", \"name\": ..., \"params\": {...}}: fixtures such as a tape measure and context such as the user's French cleat rail. Lists each item's parameters with defaults.",
        %{}
      ),
      tool(
        "templates",
        "Part templates for new_part: a holder for the user's French cleat wall, a gridfinity bin, a shadow board, a drawer insert, a hook. Each has the fiddly base right and carves the fixtures listed in its `holds`. Lists each one's parameters with defaults.",
        %{}
      ),
      tool(
        "new_part",
        """
        Create a part from a template (see `templates`): Clay copies the template into the project directory as <id>.scad, adds it to the scene as a part, renders, and returns a look. From then on <id>.scad is the part: read and edit it there, and never search the disk for the template. Another part from the same template is another new_part with a new id.
        A laser template (laser_box, laser_kerf_coupon) makes laser parts, cut from `material` (default the template's); laser_box makes one part per panel, <id>_bottom, <id>_front and so on, pinned together and glued.
        `holds` are the fixtures it carves (each one's negative space, swept along its motion); `params` set its sliders, the rest keep the template's defaults. Pin it like any part afterwards, e.g. to a rail's "seat" anchor with `at`.\
        """,
        %{
          id: %{
            type: "string",
            description: "New unique id, [a-z0-9_]+, e.g. \"board\". The file becomes <id>.scad."
          },
          template: %{type: "string", description: "Template name from `templates`."},
          holds:
            Map.put(
              @ids,
              :description,
              "Fixture ids it carves, e.g. [\"chisel\"]. Each must be in the scene already: add it first."
            ),
          params: %{
            type: "object",
            description: "Parameter values, e.g. {\"pocket_depth\": 12}.",
            additionalProperties: true
          },
          name: %{type: "string", description: "Human label. Defaults to the template's title."},
          material: %{
            type: "string",
            description: "Laser templates only: the material id to cut it from (laser_materials)."
          },
          parent: Map.fetch!(@object_props, :parent),
          anchor: Map.fetch!(@object_props, :anchor),
          transform: @transform
        },
        ["id", "template"]
      ),
      tool(
        "mat",
        "The Clay mat: a printable page with a marker in each corner. The user lays flat tools on it and takes one photo from straight above, and `trace` turns that photo into outlines in mm. Returns the download links (Letter and A4) and the photo tips; pass them on.",
        %{}
      ),
      tool(
        "trace",
        """
        Trace the tools in a photo taken on the Clay mat: true-scale outlines, good to about 0.5 mm for flat tools. A thick tool traces too big on its side away from the phone (parallax); add_traced says by how much at its thickness, and takes it out of a tool the same thickness all along. Returns the preview (every outline in its own colour with its id and size) and one line per object: id, size, area, where it lay, warnings.
        Check the preview before you use it: one outline per tool, no shadow traced as part of a tool, no two tools merged, no tool cut short. White, light-grey and bare aluminium tools don't stand out from the paper: measure those instead. Then add the ones to keep with `add_traced`.\
        """,
        %{
          photo: %{
            type: "string",
            description: "Project-relative path of the photo, e.g. .clay/media/1790_mat.jpg."
          },
          paper: %{
            type: "string",
            enum: ["auto", "letter", "a4"],
            description: "Default auto: the markers tell."
          },
          min_area: %{
            type: "number",
            description: "Leave out anything smaller than this, in mm². Default 150."
          }
        },
        ["photo"]
      ),
      tool(
        "add_traced",
        """
        Add objects from the last `trace` as fixtures: each is its outline extruded to `thickness`, standing on z = 0 where it lay on the mat, so the mat layout is kept. Ids come from the names (chisel, chisel_2). Posts the trace preview to the chat with each outline's name and thickness, renders and returns a look.
        A thick tool traces too big on its side away from the phone. Each pick's `sides` (straight, round or uneven, by the tool's shape) takes that back out; the reply says how much each tool is off.
        For a template part such as a shadow board, pass it as `parent` with its "pocket" anchor, then set_params its `holds` to the new ids. Clearance is 0.5 mm. A flat tool lifts straight out of its pocket, so there's no motion unless you pass one.\
        """,
        %{
          picks: %{
            type: "array",
            description:
              ~s|Which traced objects to add, e.g. [{"id": "t1", "name": "1/2 in chisel", "thickness": 24}].|,
            items: %{
              type: "object",
              properties: %{
                id: %{type: "string", description: "Traced id: t1, t2, ..."},
                name: %{type: "string", description: "Human label. Default \"Tool 1\" for t1."},
                thickness: %{
                  type: "number",
                  description:
                    "How tall it lies where it's thickest, in mm (a chisel at its handle); the photo can't see it, so ask. Default 10."
                },
                sides: %{
                  type: "string",
                  enum: @outline_sides,
                  description:
                    "The tool's shape, so Clay can take the parallax of its thickness back out of the outline: \"straight\" when it's that thick all along with flat faces (a tape measure, a block, pliers, a utility knife), \"round\" when it's round across all along (a pen, a marker, a dowel, a hex key), \"uneven\" for a thick handle on a thin blade or shaft (a chisel, a screwdriver, a file, a drill). Leave it out for a flat tool (a ruler, a square)."
                }
              },
              required: ["id"]
            }
          },
          parent: %{
            type: "string",
            description:
              "Pin them all to this object, e.g. the shadow board, in the mat layout relative to it."
          },
          anchor: %{type: "string", description: "Anchor on `parent`, e.g. \"pocket\"."},
          clearance: %{type: "number", description: "mm around each tool. Default 0.5."},
          motion: %{
            type: "string",
            enum: Enum.sort(Map.keys(@presets)),
            description: "A removal preset for every tool, e.g. \"lift\". Default none."
          },
          outlines: %{
            type: "string",
            description: "outlines.json of an earlier trace. Default: the latest."
          },
          render: @render_arg
        },
        ["picks"]
      ),
      tool(
        "get_reference",
        "Reference mesh analysis: dimensions, cross sections, symmetry, repeating features, with section and silhouette images.",
        %{}
      ),
      tool(
        "compare_to_reference",
        "Numeric deviation between the first part and the reference mesh, with a plain-language verdict.",
        %{}
      ),
      tool(
        "rescale_reference",
        "Rescale the reference mesh so its extent along an axis equals a real measurement in mm.",
        %{axis: %{type: "string", enum: ["x", "y", "z", "longest"]}, mm: %{type: "number"}},
        ["axis", "mm"]
      ),
      tool(
        "build_reference",
        "Build a reference mesh from uploaded media: 8+ photos use photogrammetry when Clay runs on a Mac, other photos single-image 3D; a video is split into frames; a scan file is imported (USDZ only on a Mac). Runs in the background; the user sees progress.",
        %{
          paths: %{
            type: "array",
            items: %{type: "string"},
            description: "Project-relative paths, e.g. .clay/media/123_a.jpg"
          }
        },
        ["paths"]
      ),
      tool(
        "variants",
        """
        Pictures of a design choice. Renders each option's params on a scratch copy of the project (the real files never change) and returns one look of each, saved under .clay/out/variants/. Pass them to ask_user as picture options: {"label", "image"}.
        For real choices only (a lock tongue or screw holes, one row of pockets or two), 2 to 4 options. Nothing needs undoing afterwards: set_params applies the one the user picks.\
        """,
        %{
          object: %{
            type: "string",
            description: "Object whose params change. Defaults to the only part."
          },
          options: %{
            type: "array",
            description:
              ~s|e.g. [{"label": "Tongue lock", "params": {"lock": 1}}, {"label": "Screw holes", "params": {"lock": 0, "screws": 2}}].|,
            items: %{
              type: "object",
              properties: %{
                label: %{type: "string", description: "Short name of the option."},
                params: %{
                  type: "object",
                  description: "Parameter values for this option.",
                  additionalProperties: true
                }
              },
              required: ["label", "params"]
            }
          },
          view: %{
            type: "object",
            description:
              "The one view every option is drawn from, with look's arguments (views, azimuth and elevation, fit, section, t, ...). Default: iso.",
            properties: @look_props
          }
        },
        ["options"]
      ),
      tool(
        "ask_user",
        ask_user_text(variant),
        %{
          question: %{type: "string"},
          options: %{
            type: "array",
            description:
              ~s|2-5 answers, e.g. [{"label": "80 mm"}, {"label": "85 mm"}, {"label": "I'll measure it"}].|,
            items: %{
              type: "object",
              properties:
                Map.merge(
                  %{label: %{type: "string", description: "The answer, short."}},
                  picture_option_props(variant)
                ),
              required: ["label"]
            }
          }
        },
        ["question", "options"]
      ),
      tool(
        "show_image",
        "Show an image file from the project in the chat, with a caption, e.g. a look you saved under .clay/out/looks/.",
        %{
          path: %{type: "string", description: "Project-relative path."},
          caption: %{type: "string"}
        },
        ["path"]
      ),
      tool(
        "history",
        "Saved versions of this design, newest first: number, time, who saved it (agent, user, or restore) and a label. Clay saves one after every agent turn that changed something, and the user can save one from the phone. `save` saves the current state now, with that label, e.g. before a risky change.",
        %{save: %{type: "string", description: "Label for a version saved now."}}
      ),
      tool(
        "restore",
        "Bring back version n from `history`: its .scad files and scene replace the current ones. The current state is saved as a version first, so a restore can be undone. Renders and returns a look.",
        %{n: %{type: "integer", description: "Version number from `history`."}},
        ["n"]
      ),
      tool(
        "diff",
        "What changed between version n from `history` and the current files: a unified diff of the .scad files and the scene.",
        %{n: %{type: "integer", description: "Version number from `history`."}},
        ["n"]
      )
    ]
  end

  defp source(:local), do: @source
  defp source(:worker), do: @worker_source

  # Locally a question is a card of buttons, pictures from `variants` among
  # them; the hosted worker's goes to the chat as text.
  defp ask_user_text(:local) do
    ask_user_text(
      intro: "Show the user a question with tap-able options on their phone.",
      choices:
        " A choice they can see (a lock, a divider, one row of pockets or two) gets a picture per option from `variants`.",
      shows: "card",
      cards:
        ~s|\nAn option with an `image` shows as a picture card, e.g. one from `variants` per design: {"label": "Tongue lock", "image": ".clay/out/variants/1790_1.png", "detail": "No screws. Slides on from a rail end."}. Tapping a card or a button sends its label as the answer.|
    )
  end

  defp ask_user_text(:worker) do
    ask_user_text(
      intro:
        "Ask the user a question with options: it shows in the chat as text, its options numbered.",
      choices: "",
      shows: "chat",
      cards: ""
    )
  end

  defp ask_user_text(text) do
    """
    #{text[:intro]} Every question to the user goes here, never into your reply: a dimension, a design choice, even an offer ("want me to make it wider?").#{text[:choices]}
    After calling it, write your reply: two sentences, under 40 words, on what changed, with no question mark and without repeating the question, which the #{text[:shows]} shows. Then stop; the answer arrives as the next message.#{text[:cards]}\
    """
  end

  # Locally an option can show as a picture card.
  defp picture_option_props(:local) do
    %{
      image: %{
        type: "string",
        description: "Project-relative image (a variants or look PNG) that shows this option."
      },
      detail: %{type: "string", description: "One short line under a picture card."}
    }
  end

  defp picture_option_props(:worker), do: %{}

  defp tool(name, description, props, required \\ []) do
    %{
      name: name,
      description: description,
      inputSchema: %{
        type: "object",
        properties: Map.put(props, :project, @project_arg),
        required: required
      }
    }
  end

  ## Dispatch

  def call(name, args, slug) do
    if Clay.Hosted.enabled?(),
      do: error("Hosted MCP requires a session capability."),
      else: call(name, args, slug, Projects.local_scope())
  end

  def call(name, args, slug, actor) when is_map(args) do
    cond do
      (is_struct(actor, Clay.Sessions.Session) or is_struct(actor, Clay.MCP.LocalActor)) and
          actor.project_id != slug ->
        error("The project URL must match the session capability.")

      is_struct(actor, WorkerActor) and Project.key(actor.project) != slug ->
        error("The project URL must match the session's project.")

      is_struct(actor, WorkerActor) and name in @not_on_worker ->
        error("`#{name}` is #{Clay.Hosted.message()}.")

      Application.get_env(:clay, :hosted, false) and is_nil(slug) ->
        error("Hosted MCP requires a bound project URL.")

      not is_nil(slug) and Map.has_key?(args, "project") and args["project"] != slug ->
        error("The project argument must match the bound project.")

      true ->
        call_bound(name, args, slug, actor) |> deliver_landing(actor) |> deliver_comments(actor)
    end
  end

  def call(_name, _args, _slug, _actor), do: error("Tool arguments must be an object.")

  defp deliver_landing(result, %LocalActor{project_id: id} = actor) do
    case Projects.get(actor, id) do
      {:ok, project} -> Clay.Studio.Landing.deliver(result, project)
      _ -> result
    end
  end

  defp deliver_landing(result, _actor), do: result

  defp deliver_comments(result, %LocalActor{project_id: id}) do
    case Clay.Agent.take_comments(id) do
      {key, [_ | _] = comments} ->
        project = Clay.Projects.get!(id)
        comments = Enum.map(comments, &Clay.Workpad.Comments.mark_stale(project, &1))
        Clay.Workpad.Comments.prepend(result, key, comments)

      _ ->
        result
    end
  end

  defp deliver_comments(result, _actor), do: result

  defp call_bound("list_projects", _args, _slug, %Clay.Accounts.Scope{} = actor) do
    :ok = Clay.Authz.authorize(actor, :read, {:tenant, actor.tenant_id})

    Projects.list(actor)
    |> Enum.map_join("\n", fn p ->
      "#{p.id}: #{p.title} (main: #{p.main || "none"}, reference: #{Project.reference?(p)})"
    end)
    |> text()
  end

  # The worker's own project, restored by its driver: it has no Repo, so no
  # lookup, authorization or allowance check (admission checked the allowance).
  defp call_bound("library", _args, _key, %WorkerActor{}), do: text(library_text())
  defp call_bound("templates", _args, _key, %WorkerActor{}), do: text(templates_text())

  defp call_bound(name, args, _key, %WorkerActor{project: project}) do
    project =
      if read_only_tool?(name, args), do: project, else: Projects.ensure_clay_dir!(project)

    with {:ok, _, args, nil} <-
           DraftCalls.target(name, args, project, %WorkerActor{project: project}) do
      case scene_readable(name, project) do
        :ok -> run(name, decode_strings(args), project) |> Map.drop([:check, :options])
        {:error, msg} -> error(msg)
      end
    else
      {:error, msg} -> error(msg)
    end
  end

  defp call_bound(name, _args, _slug, actor) when name in ["library", "templates", "mat"] do
    with :ok <- Clay.Authz.authorize(actor, :read, {:tenant, actor && actor.tenant_id}) do
      case name do
        "library" -> text(library_text())
        "templates" -> text(templates_text())
        "mat" -> mat()
      end
    else
      _ -> error("Unknown project or unauthorized actor.")
    end
  end

  defp call_bound(name, args, slug, actor) do
    with {:ok, project} <- Projects.get(actor, slug || args["project"]),
         :ok <- Clay.Authz.authorize(actor, :write, project),
         :ok <- active_turn(project, actor),
         :ok <- turn_tool(name, actor),
         :ok <- draft_access(args, actor),
         :ok <- allowance_access(name, args, project),
         project =
           if(read_only_tool?(name, args), do: project, else: Projects.ensure_clay_dir!(project)),
         {:ok, target, run_args, draft} <-
           DraftCalls.target(name, decode_strings(args), project, actor) do
      studio =
        if match?(%LocalActor{}, actor),
          do: Clay.Workpad.studio_tool(project, name, args, :start, nil)

      # A local turn's limit leaves out the time its calls spend here.
      turn = if match?(%LocalActor{}, actor), do: Clay.Agent.turn(project.id)

      result =
        Clay.Agent.waiting(project.id, turn, fn ->
          case scene_readable(name, target) do
            :ok ->
              Clay.Workpad.with_studio_tool(studio, fn ->
                DraftCalls.running(name, draft, fn ->
                  run(name, decode_strings(run_args), target)
                end)
              end)

            {:error, msg} ->
              error(msg)
          end
        end)

      DraftCalls.completed(name, args, project, actor, result)

      if match?(%LocalActor{}, actor),
        do: Clay.Workpad.studio_tool(project, name, args, :end, result, studio)

      saw_scene(name, args, target, actor)
      result |> Clay.Workpad.took(name, args, project, actor) |> DraftCalls.framed(draft)
    else
      {:error, :not_found} -> error("Unknown project. Pass `project` (see list_projects).")
      {:error, msg} -> error(msg)
    end
  end

  defp owner_actor?(%LocalActor{}), do: true
  defp owner_actor?(%Clay.Accounts.Scope{}), do: Clay.Hosted.owner_mode?()
  defp owner_actor?(_), do: false

  defp draft_access(%{"draft" => id}, actor) when id not in [nil, "", "null"] do
    cond do
      Clay.Hosted.enabled?() -> {:error, Clay.Hosted.message()}
      owner_actor?(actor) -> :ok
      true -> {:error, "`draft` only works inside a turn Clay runs."}
    end
  end

  defp draft_access(_args, _actor), do: :ok

  defp active_turn(project, %LocalActor{turn_id: turn_id} = actor) do
    if not LocalActor.turn_bound?(actor) or Clay.Agent.turn_live?(project.id, turn_id),
      do: :ok,
      else: {:error, "This turn was stopped."}
  end

  defp active_turn(_project, _actor), do: :ok

  defp turn_tool(name, actor)
       when name in ~w(post_note open_draft list_drafts copy_objects discard_draft) do
    cond do
      Clay.Hosted.enabled?() -> {:error, Clay.Hosted.message()}
      owner_actor?(actor) -> :ok
      true -> {:error, "`#{name}` only works inside a turn Clay runs."}
    end
  end

  defp turn_tool(_name, _actor), do: :ok

  # The in-app agent saw the scene its call left (Clay.Agent.Seen), so its own
  # changes never read as the user's. A read-only tool changed nothing, but
  # `scene` shows all of it.
  defp saw_scene(name, args, project, %LocalActor{}) do
    unless name in ~w(open_draft list_drafts discard_draft) or
             (name == "copy_objects" and args["to"] != "main") do
      if name == "scene" or not read_only_tool?(name, args), do: Seen.saw_scene(project)
    end
  end

  defp saw_scene(_name, _args, _project, _actor), do: :ok

  @read_only_tools ~w(list_drafts list_comparisons project_status scene diff get_reference hardware_catalog bom plugins_search plugin_describe post_note draw_sheet)

  defp read_only_tool?("history", args), do: not is_binary(args["save"]) or args["save"] == ""
  defp read_only_tool?(name, _args), do: name in @read_only_tools

  defp allowance_access(name, args, project) do
    if read_only_tool?(name, args) or not Clay.Allowance.for_tenant(project.tenant_id).read_only?,
      do: :ok,
      else: {:error, "Your projects are read-only. Viewing and downloads are still available."}
  end

  @scene_tools ~w(scene add_object update_object remove_object pin set_motion set_params look render check_fit printability measure)

  # A broken scene.json makes Scene.load/1 fall back to the implicit scene, so
  # every lookup would fail with a misleading "no object"; report the real problem.
  defp scene_readable(name, project) when name in @scene_tools do
    case Scene.read(project) do
      {:ok, _scene} -> :ok
      {:error, msg} -> {:error, broken_scene(msg)}
    end
  end

  defp scene_readable(_name, _project), do: :ok

  defp broken_joint_lines(scene) do
    for {id, msg} <- Scene.broken(scene),
        do:
          "! joint #{id} breaks a rule and the check skips it: #{String.trim_trailing(msg, ".")}. Fix it with `joint`."
  end

  defp broken_scene(msg) do
    ".clay/scene.json is broken: #{String.replace_prefix(msg, ".clay/scene.json: ", "")}\n" <>
      "No scene tool works until it's fixed. Fix the file with your file tools (Read, then Edit), then call `scene`."
  end

  # Some models send nested objects as JSON strings, and a string argument as a
  # JSON string literal: motion "\"lift\"".
  defp decode_strings(args) do
    Map.new(args, fn
      {k, "{" <> _ = v} when k in ~w(source transform motion section values params view volume) ->
        {k, decode_or_keep(v)}

      {k, "\"" <> _ = v} when k in ~w(motion preset) ->
        {k, decode_or_keep(v)}

      {k, "[" <> _ = v}
      when k in ~w(path points objects context fit highlight hide views options picks holds center rotate) ->
        {k, decode_or_keep(v)}

      pair ->
        pair
    end)
  end

  defp decode_or_keep(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, value} -> value
      _ -> json
    end
  end

  defp decode_or_keep(other), do: other

  ## Project

  defp run("project_status", _args, project) do
    scene = Scene.load(project)

    objects =
      Enum.map_join(scene.objects, "\n", fn o ->
        pin = if o.parent, do: " on #{o.parent}#{if o.anchor, do: "@" <> o.anchor}", else: ""
        "  #{o.id}: #{o.role}#{pin}, #{source_label(o.source)}"
      end)

    reference =
      case Studio.reference_summary(project) do
        {:ok, %{"summary" => summary}} -> summary |> String.split("\n") |> hd()
        _ -> "none"
      end

    media = Studio.media(project)

    # The worker runs no jobs: its plugin runs happen inside the tool call.
    jobs =
      if Clay.Hosted.role() == :worker or is_nil(project.id),
        do: nil,
        else:
          project.id
          |> Clay.Jobs.list()
          |> Enum.map_join("\n", &"  #{&1.kind}: #{&1.status} (#{&1.stage})")

    """
    Project: #{project.title} (#{project.slug}) in #{project.dir}
    #{if scene.error, do: "! " <> broken_scene(scene.error) <> "\n", else: ""}#{Enum.map_join(broken_joint_lines(scene), &(&1 <> "\n"))}Scene (#{length(scene.objects)} objects; `scene` for detail):
    #{if objects == "", do: "  (empty)", else: objects}
    Last render: #{last_render(project)}
    Reference scan: #{reference}#{if reference != "none", do: " (get_reference for detail)", else: ""}
    Photos and frames: #{length(media)}#{if media != [], do: ", newest: " <> Enum.join(Enum.take(media, 4), ", "), else: ""}
    #{jobs_line(jobs)}\
    """
    |> text()
  end

  ## Scene

  defp run("scene", _args, project), do: text(scene_text(project))

  defp run("add_object", %{"id" => id} = args, project) when is_binary(id) do
    result = History.hold(project, "agent", fn _save -> add_object(project, id, args) end)

    case result do
      {:ok, obj, volumes, scene, motion} ->
        after_change(
          project,
          args,
          "Added #{id}#{and_its(Enum.map(volumes, & &1["id"]))}: #{role_text(scene, obj)}, #{source_label(obj.source)}.",
          obj.id,
          motion
        )

      {:error, msg} ->
        error(msg)
    end
  end

  defp run("update_object", %{"id" => id} = args, project) when is_binary(id) do
    result = History.hold(project, "agent", fn _save -> update_object(project, id, args) end)

    case result do
      {:ok, headline, motion} -> after_change(project, args, headline, id, motion)
      {:error, msg} -> error(msg)
    end
  end

  # The headline names every volume that went: the part's own and those on
  # the plugin sources it took along.
  defp run("remove_object", %{"id" => id} = args, project) do
    case Scene.remove_object(project, id) do
      {:ok, volumes} ->
        after_change(project, args, "Removed #{id}#{and_its(volumes)}.", nil, :keep)

      {:error, msg} ->
        error(msg)
    end
  end

  defp run("pin", %{"id" => id} = args, project) do
    to = blank(args["to"])
    anchor = blank(args["anchor"])

    at = blank(args["at"])
    scene = Scene.load(project)

    with :ok <- exists(scene, id),
         :ok <- if(to, do: exists(scene, to), else: :ok),
         {:ok, anchors} <- anchors_for_pin(project, [{to, anchor}, {id, at}]),
         {:ok, transform} <- pin_transform(project, id, to, anchor, at, args, anchors),
         {:ok, _} <-
           Scene.update_object(project, id, %{
             "parent" => to,
             "anchor" => anchor,
             "at" => at,
             "transform" => transform
           }) do
      where = if to, do: "to #{to}#{if anchor, do: " at anchor " <> anchor}", else: "to the world"
      where = if at, do: "#{where} by its anchor #{at}", else: where

      after_change(
        project,
        args,
        "Pinned #{id} #{where}; transform #{transform_label(transform)}.",
        id,
        :keep
      )
    else
      {:error, msg} -> error(msg)
    end
  end

  defp run("set_motion", %{"id" => id} = args, project) do
    motion =
      cond do
        match?([_ | _], args["path"]) -> %{"path" => args["path"]}
        args["preset"] in [nil, "none"] -> nil
        true -> {args["preset"], args["distance"]}
      end

    if Scene.get(Scene.load(project), id) do
      after_change(project, Map.put_new(args, "t", 0.5), nil, id, motion)
    else
      error("No object #{id}. Objects: #{object_ids(project)}")
    end
  end

  defp run("set_params", %{"values" => values} = args, project) when is_map(values) do
    scene = Scene.load(project)

    with {:ok, asked} <- params_target(scene, args["object"]),
         obj = root_source(scene, asked),
         :ok <- apply_params(project, obj, values) do
      traced =
        case Scene.get(Scene.load(project), obj.id) do
          %Object{source: %{"type" => "outline"}} = now -> parallax_note([now])
          _ -> ""
        end

      stale =
        if obj.id != asked.id,
          do: ~s( #{asked.id} is stale now: plugin_run {"rerun": "#{asked.id}"} updates it.),
          else: ""

      after_change(
        project,
        args,
        "Set #{obj.id}: #{Enum.map_join(values, ", ", fn {k, v} -> "#{k} = #{param_value(v)}" end)}.#{traced}#{stale}",
        obj.id,
        :keep
      )
    else
      {:error, msg} -> error(msg)
    end
  end

  ## Seeing

  defp run("render", _args, project) do
    case render(project, views: true) do
      {:ok, summary, views} when is_binary(views) ->
        # views.png is rewritten by every render; the chat keeps its own copy.
        rel = ".clay/out/renders/#{System.os_time(:millisecond)}.png"
        File.mkdir_p!(Path.join(project.dir, ".clay/out/renders"))
        File.cp!(views, Path.join(project.dir, rel))
        Chat.append(project, :image, path: rel, caption: "render")

        ok([
          %{type: "text", text: summary <> assembly_note(project) <> "\n\nImage: #{rel}"},
          image_content(views)
        ])

      {:ok, summary, _} ->
        text(summary <> "\n\n(no image)")

      {:error, msg} ->
        error(msg)
    end
  end

  defp run("look", args, project) do
    stale = refresh(project)

    with {:ok, opts} <- look_opts(project, args),
         {:ok, rel, image} <- look_with(project, opts) do
      emit_look_cue(project, args, opts, rel)
      ok([%{type: "text", text: "#{stale}#{look_label(args, opts)}\nSaved: #{rel}"}, image])
    else
      {:error, msg} -> error(stale <> msg)
    end
  end

  # Assembly.check_fit renders first, so it always sees the current files.
  defp run("check_fit", _args, project) do
    with {:ok, fit} <- Assembly.check_fit(project) do
      pairs = fit["pairs"] || fit[:pairs] || []
      verdict = fit["verdict"] || fit[:verdict] || ""
      bad = pairs |> Enum.reject(&(pair_status(&1) == "ok")) |> Enum.with_index(1)
      numbers = Map.new(bad, fn {pair, i} -> {pair, i} end)

      proud = standing_proud(project)

      summary =
        [verdict | Enum.map(pairs, &pair_line(&1, numbers[&1]))]
        |> Kernel.++(standing_proud_lines(proud))
        |> Enum.reject(&(&1 in [nil, ""]))
        |> Enum.join("\n")

      result =
        if bad == [] do
          text(summary)
        else
          worst_t =
            bad
            |> Enum.map(&elem(&1, 0))
            |> Enum.max_by(&num_or(&1["max_interference_mm3"], 0))
            |> Map.get("worst_t")

          worst_t = num_or(worst_t, 0)
          ids = bad |> Enum.flat_map(fn {p, _} -> [p["part"], p["other"]] end) |> Enum.uniq()

          markers =
            for {pair, i} <- bad,
                at = problem_spot(pair),
                do: %{"at" => at, "label" => "#{i}", "color" => "#111827"}

          # The overlap itself, solid red with everything else ghosted, shows exactly where
          # two things collide; a tight pair has no volume, so its fixture is highlighted.
          {collided, tight} = Enum.split_with(bad, fn {p, _} -> is_binary(p["collision_stl"]) end)

          volumes =
            for {p, i} <- collided do
              %{
                "id" => "#{p["other"]}__#{p["part"]}",
                "label" => "#{i}. #{p["other"]} in #{p["part"]}",
                "stl" => p["collision_stl"],
                "matrix" => Math.identity(),
                "color" => "#dc2626",
                "alpha" => 1.0,
                "highlight" => true
              }
            end

          look_args = %{
            "fit" => ids,
            "highlight" => tight |> Enum.map(fn {p, _} -> p["other"] end) |> Enum.uniq(),
            "t" => worst_t,
            "markers" => markers,
            "extra" => volumes
          }

          case look(project, look_args) do
            {:ok, rel, image} ->
              note =
                "Numbered markers show where each problem is#{if collided != [], do: "; overlaps are solid red, everything else ghosted", else: ""}; drawn at t = #{num(worst_t)}. Saved: #{rel}"

              ok([%{type: "text", text: summary <> "\n\n" <> note}, image])

            {:error, _} ->
              text(summary)
          end
        end

      Map.put(result, :check, Clay.Workpad.fit_check(pairs, proud))
    else
      {:error, msg} -> error(to_message(msg))
    end
  end

  defp run("printability", args, project) do
    scene = Scene.load(project)

    with {:ok, obj} <- part_target(scene, args["id"]),
         :ok <- not_a_volume(scene, obj),
         stale = refresh(project),
         {:ok, result, turned} <- printability(project, obj.id, args["rotate"]) do
      # The summary already lists the issues, numbered as in the image.
      summary =
        result["summary"] ||
          Enum.map_join(result["issues"] || [], "\n", fn i -> "- #{i["kind"]}: #{i["detail"]}" end)

      summary =
        if turned,
          do:
            "Turned by rotate #{vec(turned)} for printing and set down on the bed at z = 0; positions below are in that turned pose, so z is the height above the bed.\n" <>
              summary,
          else: summary

      image = result["image"]
      content = [%{type: "text", text: stale <> summary}]

      ok(
        if(is_binary(image) and File.exists?(image),
          do: content ++ [image_content(image)],
          else: content
        )
      )
      |> Map.put(:check, Clay.Workpad.print_check(result))
    else
      {:error, msg} -> error(to_message(msg))
    end
  end

  defp run("measure", args, project) do
    t = num_or(args["t"], 0)

    case {args["objects"], args["points"]} do
      {[a, b], _} when is_binary(a) and is_binary(b) and a != b -> measure_gap(project, a, b, t)
      {[a | same], _} when is_binary(a) and same in [[], [a]] -> measure_object(project, a, t)
      {_, [[_, _, _] = p, [_, _, _] = q]} -> measure_points(project, p, q)
      _ -> error("Pass `objects` with one or two ids, or `points` with two [x, y, z].")
    end
  end

  ## Templates, tracing and variants

  defp run("new_part", %{"id" => id, "template" => template} = args, project)
       when is_binary(id) and is_binary(template) do
    attrs =
      for {k, v} <- Map.take(args, ~w(params holds name material parent anchor transform)),
          v not in [nil, "", [], %{}],
          into: %{},
          do: {k, v}

    case Templates.create(project, template, id, attrs) do
      {:ok, obj} ->
        holds = List.wrap(attrs["holds"])

        panels =
          for o <- Scene.load(project).objects,
              o.id != obj.id and o.source["file"] == obj.source["file"],
              do: o.id

        made =
          if panels == [],
            do: obj.id,
            else:
              "#{obj.id} and #{Enum.join(panels, ", ")}, a laser part per panel pinned to #{obj.id} and joined as the template says (the scene tool lists the joints),"

        after_change(
          project,
          args,
          "Created #{made} from the #{template} template#{if holds != [], do: ", carving " <> Enum.join(holds, ", ")}. " <>
            "Its code is #{obj.source["file"]} in the project directory, the part's file from now on: read and edit it there, and set_params sets its sliders.",
          obj.id,
          :keep
        )

      {:error, msg} ->
        error(to_message(msg))
    end
  end

  defp run("trace", %{"photo" => photo} = args, project) when is_binary(photo) do
    opts =
      for {key, opt} <- [{"paper", :paper}, {"min_area", :min_area}],
          value = blank(args[key]),
          value != nil,
          do: {opt, value}

    case Tracing.run(project, photo, opts) do
      {:ok, traced} ->
        fit =
          if is_number(traced.marker_rms_mm),
            do: "; the markers fit to #{num(traced.marker_rms_mm)} mm",
            else: ""

        lines =
          [
            "Traced #{length(traced.objects)} objects on the #{traced.paper} mat#{fit}. Sizes are width x height on the mat, positions in the scene frame (mm, +Y away from the photographer)."
            | Enum.map(traced.objects, &traced_line/1)
          ] ++
            Enum.map(traced.warnings, &("! " <> &1)) ++
            [
              "Preview: #{traced.preview} (show_image it to the user). Outlines: #{traced.outlines}.",
              "A photo can't see thickness: ask each tool's with ask_user, where it's thickest, and its shape, which is add_traced's sides: straight when it's that thick all along with flat faces (a tape measure, a block, pliers), round when it's round across (a pen, a hex key), uneven for a thick handle on a thin blade or shaft (a chisel, a screwdriver, a file, a drill), none for a flat tool. Any parallax above is for 10 mm and grows with thickness; add_traced gives each tool's at its own. Then add_traced the ones to keep."
            ]

        preview = traced.preview && Path.join(project.dir, traced.preview)
        image = if preview && File.regular?(preview), do: [image_content(preview)], else: []
        ok([%{type: "text", text: Enum.join(lines, "\n")} | image])

      {:error, msg} ->
        error(to_message(msg))
    end
  end

  defp run("add_traced", %{"picks" => [_ | _] = picks} = args, project) do
    {path, motion} =
      case args["motion"] do
        %{"path" => [_ | _]} = path -> {path, :keep}
        none when none in [nil, "", "none", "null"] -> {nil, :keep}
        preset -> {nil, {preset, nil}}
      end

    opts =
      [
        parent: blank(args["parent"]),
        anchor: blank(args["anchor"]),
        clearance: number(args["clearance"]),
        motion: path
      ]
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)

    outlines = blank(args["outlines"]) || Tracing.latest(project)

    with :ok <- known_preset(motion),
         {:ok, picks} <- traced_picks(picks),
         {:ok, objects} <- Tracing.add_objects(project, outlines, picks, opts) do
      ids = Enum.map(objects, & &1.id)
      shown = show_trace(project, outlines, picks, objects)

      after_change(
        project,
        args,
        "Added #{length(ids)} traced #{if length(ids) == 1, do: "fixture", else: "fixtures"}: #{Enum.join(ids, ", ")}.#{carve_hint(project, opts[:parent], ids)}#{parallax_note(objects)}#{shown}",
        ids,
        motion
      )
    else
      {:error, msg} -> error(to_message(msg))
    end
  end

  defp run("variants", %{"options" => [_ | _] = options} = args, project) do
    scene = Scene.load(project)

    view =
      case args["view"] do
        %{} = view -> view
        name when name in @view_names -> %{"views" => [name]}
        _ -> %{}
      end

    with {:ok, obj} <- params_target(scene, blank(args["object"])),
         {:ok, options} <- variant_options(options) do
      stale = refresh(project)
      stamp = System.os_time(:millisecond)

      results =
        options
        |> Enum.with_index(1)
        |> Task.async_stream(
          fn {option, i} -> variant(project, obj, option, i, stamp, view) end,
          max_concurrency: length(options),
          timeout: to_timeout(minute: 15),
          on_timeout: :kill_task
        )
        |> Enum.zip_with(Enum.with_index(options, 1), fn
          {:ok, result}, {option, i} -> {option, i, result}
          {:exit, reason}, {option, i} -> {option, i, {:error, "stopped: #{inspect(reason)}"}}
        end)

      lines =
        for {option, i, result} <- results do
          "#{i}. #{option["label"]} (#{Enum.map_join(option["params"], ", ", fn {k, v} -> "#{k} = #{param_value(v)}" end)}): " <>
            case result do
              {:ok, rel, info} -> "#{variant_note(obj.id, info)} Image: #{rel}"
              {:error, msg} -> "failed: #{to_message(msg)}"
            end
        end

      images =
        for {_option, _i, {:ok, rel, _info}} <- results,
            do: image_content(Path.join(project.dir, rel))

      intro =
        "#{stale}Each option rendered on a scratch copy of the project; #{obj.id}'s real file and the scene are unchanged."

      outro =
        if images == [],
          do: [],
          else: [
            ~s|Ask with ask_user, options like {"label": "#{hd(options)["label"]}", "image": "<its image>"}; set_params applies the pick.|
          ]

      summary = Enum.join([intro | lines] ++ outro, "\n")

      {options, _} =
        Enum.map_reduce(results, 0, fn {option, _, result}, picture ->
          row = %{"label" => option["label"], "values" => option["params"]}

          case result do
            {:ok, _, _} -> {Map.put(row, "picture", picture), picture + 1}
            {:error, message} -> {Map.put(row, "error", to_message(message)), picture}
          end
        end)

      if images == [],
        do: error(summary),
        else: Map.put(ok([%{type: "text", text: summary} | images]), :options, options)
    else
      {:error, msg} -> error(to_message(msg))
    end
  end

  ## History

  defp run("history", %{"save" => label}, project) when is_binary(label) and label != "" do
    case History.checkpoint(project, label, "agent") do
      {:ok, meta} -> text("Saved as ##{meta["n"]} (#{label}).")
      :unchanged -> text("Nothing changed since the last version, so nothing was saved.")
      {:error, msg} -> error(to_message(msg))
    end
  end

  defp run("history", _args, project) do
    case History.list(project) do
      [] ->
        text(
          "No saved versions yet. Clay saves one after every agent turn that changes something, and when the user taps Save version."
        )

      revisions ->
        text(Enum.map_join(revisions, "\n", &revision_line/1))
    end
  end

  defp run("restore", %{"n" => n} = args, project) do
    with {:ok, n} <- revision_number(n),
         {:ok, meta} <- History.restore(project, n) do
      undo =
        if meta["before"],
          do: " What it replaced is saved as ##{meta["before"]}; restore that to undo.",
          else: ""

      after_change(project, args, "Restored ##{n} (#{meta["label"]}).#{undo}", nil, :keep)
    else
      {:error, msg} -> error(to_message(msg))
    end
  end

  defp run("diff", %{"n" => n}, project) do
    with {:ok, n} <- revision_number(n),
         %{} <- History.get(project, n) || {:error, "No version ##{n}; see `history`."} do
      text(History.diff(project, n))
    else
      {:error, msg} -> error(msg)
    end
  end

  ## Reference and chat

  defp run("get_reference", _args, project) do
    case Studio.reference_summary(project) do
      {:ok, analysis} ->
        images =
          Project.path(project, "analysis/*.png")
          |> Path.wildcard()
          |> Enum.map(&image_content/1)

        detail = Map.drop(analysis, ["summary"]) |> Jason.encode!() |> String.slice(0, 12_000)

        ok([
          %{type: "text", text: "#{analysis["summary"]}\n\nDetail (JSON, truncated):\n#{detail}"}
          | images
        ])

      _ ->
        error("No reference mesh yet. Upload photos, a video or a scan, or call build_reference.")
    end
  end

  defp run("compare_to_reference", _args, project) do
    case Studio.compare(project) do
      {:ok, result} ->
        numbers = Map.drop(result, ["event", "elapsed_s", "verdict"])
        text("#{result["verdict"]}\n\nNumbers (mm):\n#{Jason.encode!(numbers, pretty: true)}")

      {:error, msg} ->
        error(msg)
    end
  end

  defp run("rescale_reference", %{"axis" => axis, "mm" => mm}, project)
       when axis in ~w(x y z longest) do
    case Studio.rescale_reference(project, axis, mm) do
      {:ok, done} ->
        text("Rescaled. New bbox (mm): #{inspect(done["bbox_mm"])}\n\n#{done["summary"]}")

      {:error, msg} ->
        error(to_string(msg))
    end
  end

  defp run("build_reference", %{"paths" => paths}, project) do
    abs =
      Enum.flat_map(paths, fn rel ->
        case Projects.safe_path(project, rel) do
          {:ok, path} -> if File.exists?(path), do: [path], else: []
          :error -> []
        end
      end)

    case abs != [] && Pipeline.build_reference(project, abs) do
      id when is_binary(id) ->
        text("Started job #{id}. Check project_status for progress; the user sees it live.")

      {:error, message} ->
        error(message)

      _ ->
        error("None of those paths are usable media in this project.")
    end
  end

  defp run("ask_user", %{"question" => question, "options" => [_ | _] = options}, project)
       when is_binary(question) do
    case question_options(project, options) do
      {:ok, options} ->
        Chat.append(project, :question, text: question, options: options)
        # The worker's question goes to the chat as text.
        shows = if Clay.Hosted.role() == :worker, do: "chat", else: "card"

        text(
          "The question is on the user's screen. Now write your reply: two sentences, under 40 words, on what changed, with no question mark and without the question, which the #{shows} shows. Then stop; their answer arrives as the next message."
        )

      {:error, msg} ->
        error(msg)
    end
  end

  defp run("show_image", %{"path" => rel} = args, project) do
    with {:ok, path} <- Projects.safe_path(project, rel),
         true <- File.exists?(path),
         {:ok, rel} <- Projects.relative_path(project, path) do
      Chat.append(project, :image,
        path: rel,
        caption: args["caption"]
      )

      text("Shown.")
    else
      _ -> error("No such file in this project: #{rel}")
    end
  end

  defp run(name, args, project) do
    case Enum.find(@groups, &(name in Enum.map(&1.definitions(), fn d -> d.name end))) do
      nil -> error("Unknown tool or missing arguments: #{name}. See the tool's schema.")
      group -> group.run(name, args, project)
    end
  end

  ## Tracing

  defp traced_line(o) do
    holes = length(o["holes"] || [])

    [
      "- #{o["id"]}: #{size_label(o["bbox_mm"])} mm, #{num(o["area_mm2"])} mm², at #{vec(o["centroid"])}",
      if(holes > 0, do: "#{holes} #{if holes == 1, do: "hole", else: "holes"}"),
      if(o["touches_edge"], do: "touches the edge of the working area, so it may be cut off"),
      if(o["incomplete"], do: "incomplete: much of its outline is a guess")
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(", ")
  end

  # A pick may come as a bare id, or as a JSON string from models that flatten objects.
  defp traced_picks(picks) do
    Enum.reduce_while(picks, {:ok, []}, fn pick, {:ok, acc} ->
      case decode_or_keep(pick) do
        %{} = pick ->
          {:cont, {:ok, acc ++ [pick]}}

        id when is_binary(id) ->
          {:cont, {:ok, acc ++ [%{"id" => id}]}}

        other ->
          {:halt,
           {:error,
            "A pick is {\"id\": \"t1\", \"name\": ..., \"thickness\": ...}, not #{inspect(other)}."}}
      end
    end)
  end

  # The trace's preview in the chat, captioned with which outline became which tool, so the
  # user can catch a mix-up (a chisel's thickness on the screwdriver) before it's carved.
  defp show_trace(%Project{id: nil}, _outlines, _picks, _objects), do: ""

  defp show_trace(project, outlines, picks, objects) do
    with {:ok, path} <- Projects.safe_path(project, outlines),
         preview = Path.join(Path.dirname(path), "preview.png"),
         true <- File.regular?(preview),
         {:ok, rel} <- Projects.relative_path(project, preview) do
      caption =
        Enum.zip_with(picks, objects, fn pick, obj ->
          sides = if obj.source["sides"], do: ", #{obj.source["sides"]}", else: ""
          "#{pick["id"]} #{obj.name} #{num(obj.source["thickness"])} mm#{sides}"
        end)
        |> Enum.join(" · ")

      Chat.append(project, :image, path: rel, caption: caption)
      " The trace preview is in the chat, captioned with each outline's name and thickness."
    else
      _ -> ""
    end
  end

  # How far each traced tool's far side is off from parallax at its thickness: taken out
  # by its `sides`, left in on purpose for "uneven" (so its blade isn't cut), or left in
  # for want of sides (docs/TRACING.md, "Taking parallax out").
  defp parallax_note(objects) do
    rows = for obj <- objects, p = Tracing.parallax(obj.source), do: {obj, p}
    taken = for {obj, p} <- rows, p.taken >= 0.1, do: {obj, p.taken}
    left = for {obj, %{taken: t, grow: g}} <- rows, t < 0.1, g >= 1.0, do: {obj, g}
    {uneven, bare} = Enum.split_with(left, fn {obj, _} -> obj.source["sides"] == "uneven" end)

    listed = fn items ->
      items
      |> Enum.sort_by(&elem(&1, 1), :desc)
      |> Enum.map_join(", ", fn {obj, mm} ->
        sides = if obj.source["sides"], do: ", #{obj.source["sides"]}", else: ""
        "#{num(Float.round(mm, 1))} mm on #{obj.id} (#{num(obj.source["thickness"])} mm#{sides})"
      end)
    end

    [
      if(taken != [], do: " Parallax taken off the far side: up to #{listed.(taken)}."),
      if(uneven != [],
        do:
          " An uneven tool's far side stays as traced, so its blade isn't cut, and its pocket is that much loose on the side away from the phone: up to #{listed.(uneven)}."
      ),
      if(bare != [],
        do:
          " Parallax left in, so these pockets are loose on the side away from the phone: up to #{listed.(bare)}. set_params each one's sides to take it out: \"straight\" or \"round\" for a tool that thick all along, \"uneven\" for a thick handle on a thin blade or shaft."
      )
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join()
  end

  # Pinned into a template part, the tools aren't carved until its holds list them.
  defp carve_hint(project, parent, ids) when is_binary(parent) do
    with %Object{source: %{"type" => "scad", "file" => file}} <-
           Scene.get(Scene.load(project), parent),
         {:ok, holds} <- holds(project, file) do
      holds = Jason.encode!(Enum.uniq(holds ++ ids))

      " #{parent} carves them once its holds list them: set_params with object #{inspect(parent)} and values {\"holds\": #{holds}}."
    else
      _ -> ""
    end
  end

  defp carve_hint(_project, _parent, _ids), do: ""

  defp known_preset({preset, _distance}) when is_map_key(@presets, preset), do: :ok

  defp known_preset({preset, _distance}) when is_binary(preset),
    do: {:error, unknown_preset(preset)}

  defp known_preset({other, _distance}),
    do: {:error, ~s(motion is a preset name such as "lift", not #{inspect(other)}.)}

  defp known_preset(_motion), do: :ok

  defp number(n) when is_number(n), do: n

  defp number(s) when is_binary(s) do
    case Float.parse(s) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp number(_), do: nil

  ## Variants

  @max_variants 4

  defp variant_options(options) when length(options) > @max_variants,
    do:
      {:error,
       "At most #{@max_variants} options at a time; a phone shows two per row. Nothing was rendered."}

  defp variant_options(options) do
    Enum.reduce_while(options, {:ok, []}, fn option, {:ok, acc} ->
      case decode_or_keep(option) do
        %{"label" => label, "params" => params} when is_binary(label) and label != "" ->
          case decode_or_keep(params) do
            %{} = params when map_size(params) > 0 ->
              {:cont, {:ok, acc ++ [%{"label" => label, "params" => params}]}}

            _ ->
              {:halt, {:error, "Option #{inspect(label)} has no params to change."}}
          end

        other ->
          {:halt,
           {:error,
            "Each option is {\"label\": ..., \"params\": {...}}, not #{Jason.encode!(other)}. Nothing was rendered."}}
      end
    end)
  end

  # One option, rendered in a scratch copy of the project and looked at from
  # `view`. Its params go in as -D defines, never into a file: .scad files in
  # subfolders are links to the real ones.
  defp variant(project, obj, %{"params" => params}, i, stamp, view) do
    work = Project.path(project, "out/variants/work_#{System.unique_integer([:positive])}")
    out = Project.path(project, "out/variants/#{stamp}_#{i}.png")

    # The scratch copy is written before any render checks its folders.
    with :ok <- Assembly.inside(project, work) do
      try do
        scratch = Projects.scratch(project, work)

        with :ok <- variant_params(scratch, Scene.get(Scene.load(scratch), obj.id), params),
             {:ok, result} <- variant_render(scratch),
             {:ok, opts} <- look_opts(scratch, variant_view(view)),
             {:ok, _} <- Assembly.look(scratch, opts ++ [out: out, size: [800, 800]]) do
          {:ok, Path.relative_to(out, project.dir), result.objects[obj.id]}
        end
      after
        Clay.SafePath.rm_rf(work)
      end
    end
  end

  defp variant_params(scratch, %Object{source: %{"type" => "scad"} = source} = obj, params) do
    known = scratch |> Studio.params(obj.id) |> Enum.map(& &1.name)
    known = if holds(scratch, source["file"]) == :none, do: known, else: known ++ ["holds"]

    case Enum.reject(Map.keys(params), &(&1 in known)) do
      [] ->
        defines = Map.merge(source["defines"] || %{}, params)

        with {:ok, _} <-
               Scene.update_object(scratch, obj.id, %{"source" => %{"defines" => defines}}),
             do: :ok

      unknown ->
        {:error,
         "#{obj.id} has no parameter #{Enum.join(unknown, ", ")} (it has #{Enum.join(known, ", ")})."}
    end
  end

  defp variant_params(scratch, obj, params), do: apply_params(scratch, obj, params)

  # The ids in a part's `holds = [...]` list (a string list is valid JSON), or :none.
  defp holds(project, file) do
    with {:ok, source} <- File.read(Path.join(project.dir, file)),
         [_, list] <- Regex.run(~r/^\s*holds\s*=\s*([^;]*);/m, source) do
      case Jason.decode(list) do
        {:ok, ids} when is_list(ids) -> {:ok, ids}
        _ -> {:ok, []}
      end
    else
      _ -> :none
    end
  end

  defp variant_render(scratch) do
    case Assembly.render(scratch, views: false, broadcast: false) do
      {:ok, result} ->
        {:ok, result}

      {:error, %{} = errors} ->
        {:error,
         Enum.map_join(errors, "\n", fn {id, log} -> "#{id}: #{String.trim(to_string(log))}" end)}

      {:error, other} ->
        {:error, to_message(other)}
    end
  end

  # One picture per option: a single iso view unless the agent picked its own.
  defp variant_view(view) do
    if Enum.any?(~w(views azimuth elevation), &Map.has_key?(view, &1)),
      do: view,
      else: Map.put(view, "views", ["iso"])
  end

  defp variant_note(id, %{bbox: %{size: size}} = info) do
    volume = info.stats["volume_mm3"]
    volume = if is_number(volume), do: ", #{num(volume / 1000)} cm³", else: ""
    warnings = Enum.take(info.warnings || [], 3)
    "#{id} #{size_label(size)} mm#{volume}#{Enum.map_join(warnings, "", &("; ! " <> &1))}."
  end

  defp variant_note(id, _info), do: "#{id} has no geometry."

  ## Versions

  defp revision_line(meta),
    do: Enum.join(["##{meta["n"]}", clock(meta["at"]), meta["source"], meta["label"]], " · ")

  # Local wall-clock time, with the day when it isn't today.
  defp clock(iso) do
    with true <- is_binary(iso),
         {:ok, at, _offset} <- DateTime.from_iso8601(iso) do
      local =
        at
        |> DateTime.to_unix()
        |> :calendar.system_time_to_local_time(:second)
        |> NaiveDateTime.from_erl!()

      today = :calendar.local_time() |> NaiveDateTime.from_erl!() |> NaiveDateTime.to_date()

      if NaiveDateTime.to_date(local) == today,
        do: Calendar.strftime(local, "%H:%M"),
        else: Calendar.strftime(local, "%b %-d %H:%M")
    else
      _ -> to_string(iso)
    end
  end

  defp revision_number(n) when is_integer(n) and n > 0, do: {:ok, n}
  defp revision_number(n) when is_float(n) and n > 0 and n == trunc(n), do: {:ok, trunc(n)}

  defp revision_number(n) when is_binary(n) do
    case Integer.parse(String.trim_leading(String.trim(n), "#")) do
      {n, ""} when n > 0 -> {:ok, n}
      _ -> revision_number(nil)
    end
  end

  defp revision_number(_), do: {:error, "`n` is a version number from `history`, e.g. 12."}

  ## Questions

  @image_exts ~w(.png .jpg .jpeg .webp)

  # Stored as the phone shows them: a plain label is a button, an option with
  # an image is a picture card. Codex may send an option as a JSON string.
  defp question_options(project, options) do
    Enum.reduce_while(options, {:ok, []}, fn option, {:ok, acc} ->
      case question_option(project, option) do
        {:ok, option} -> {:cont, {:ok, acc ++ [option]}}
        {:error, msg} -> {:halt, {:error, msg}}
      end
    end)
  end

  defp question_option(project, "{" <> _ = json) do
    case Jason.decode(json) do
      {:ok, %{} = option} -> question_option(project, option)
      _ -> {:ok, String.trim(json)}
    end
  end

  defp question_option(_project, label) when is_binary(label) do
    case String.trim(label) do
      "" -> {:error, "An option is empty; nothing was asked."}
      label -> {:ok, label}
    end
  end

  defp question_option(_project, n) when is_number(n), do: {:ok, num(n)}

  defp question_option(project, %{"label" => label} = option) when is_binary(label) do
    detail = blank(option["detail"])

    cond do
      String.trim(label) == "" ->
        {:error, "An option is empty; nothing was asked."}

      image = blank(option["image"]) ->
        with {:ok, rel} <- option_image(project, image) do
          {:ok, put_some(%{"label" => String.trim(label), "image" => rel}, "detail", detail)}
        end

      detail ->
        {:ok, %{"label" => String.trim(label), "detail" => detail}}

      true ->
        {:ok, String.trim(label)}
    end
  end

  defp question_option(_project, other),
    do:
      {:error,
       "Each option is {\"label\": ..., \"image\": ..., \"detail\": ...} with only the label required; got #{Jason.encode!(other)}. Nothing was asked."}

  defp option_image(project, image) do
    with {:ok, path} <- Projects.safe_path(project, image),
         true <- File.regular?(path),
         true <- String.downcase(Path.extname(path)) in @image_exts do
      Projects.relative_path(project, path)
    else
      _ ->
        {:error,
         "No image #{image} in this project, so nothing was asked. Use a PNG from variants or look (they're under .clay/out/)."}
    end
  end

  # A volume prints as part of its part, turned or not (Assembly.printability/2).
  defp not_a_volume(scene, %Object{role: "volume"} = v),
    do: {:error, "#{v.id} is a volume on #{Volume.of(scene, v)}: check #{Volume.of(scene, v)}"}

  defp not_a_volume(_scene, _obj), do: :ok

  defp printability(project, id, rotate) do
    with {:ok, result} <- Assembly.printability(project, id, rotate) do
      {:ok, result, if(result["rotate"] != [0, 0, 0], do: result["rotate"])}
    end
  end

  defp add_object(project, id, args) do
    scene = Scene.load(project)

    if Scene.get(scene, id) do
      {:error, "#{id} already exists. Change it with update_object, or pick another id."}
    else
      with {:ok, [base | volumes]} <- copy_base(project, scene, id, args),
           {:ok, motion, attrs} <- object_attrs(args),
           attrs = base |> Map.merge(attrs) |> Map.put("id", id),
           {:ok, attrs} <- write_code(project, attrs, args["code"], nil),
           {:ok, attrs} <- import_scan(project, attrs, id),
           {:ok, [obj | _]} <- Scene.add_objects(project, [attrs | volumes]) do
        {:ok, obj, volumes, scene, motion}
      end
    end
  end

  defp update_object(project, id, args) do
    case Scene.get(Scene.load(project), id) do
      nil ->
        {:error, "No object #{id}. Objects: #{object_ids(project)}"}

      old ->
        with {:ok, motion, attrs} <- object_attrs(args),
             attrs = merge_values(old, attrs),
             {:ok, attrs} <- write_code(project, attrs, args["code"], old),
             {:ok, _obj} <-
               if(attrs == %{}, do: {:ok, old}, else: Scene.update_object(project, id, attrs)) do
          changed = Map.keys(attrs) ++ if(args["code"] in [nil, ""], do: [], else: ["code"])

          headline =
            if changed == [],
              do: "Updated #{id}.",
              else: "Updated #{id}: #{Enum.join(changed, ", ")}."

          {:ok, headline, motion}
        end
    end
  end

  ## Editing helpers

  # add_object's `copy`: the object to duplicate as the attrs to start from,
  # then its volumes' copies (Studio.copy_family/4).
  defp copy_base(project, scene, id, %{"copy" => from}) when is_binary(from) and from != "" do
    case Scene.get(scene, from) do
      nil ->
        {:error, "No object #{from} to copy. Objects: #{object_ids(project)}"}

      o ->
        size =
          Enum.find_value((Assembly.manifest(project) || %{})["objects"] || [], fn
            %{"id" => ^from, "bbox" => %{"size" => size}} -> size
            _ -> nil
          end)

        {:ok, Studio.copy_family(scene, o, id, size)}
    end
  end

  defp copy_base(_project, _scene, _id, %{"role" => role, "source" => source})
       when is_binary(role) and is_map(source),
       do: {:ok, [%{}]}

  defp copy_base(_project, _scene, _id, _args),
    do:
      {:error,
       "add_object needs `role` and `source`, or `copy` with the id of an object to duplicate."}

  # Splits tool arguments into scene attrs and a motion change. `motion` may be
  # a preset, which needs the rendered size, so it's applied after the first render.
  # A bad preset fails here, before anything is written.
  defp object_attrs(args) do
    attrs = Map.take(args, Object.fields() -- ["id"])

    attrs =
      case attrs do
        %{"source" => %{"code" => _} = source} ->
          Map.put(attrs, "source", Map.delete(source, "code"))

        _ ->
          attrs
      end

    case Map.fetch(attrs, "motion") do
      {:ok, none} when none in ["none", "null", ""] ->
        {:ok, :keep, Map.put(attrs, "motion", nil)}

      {:ok, preset} when is_binary(preset) and is_map_key(@presets, preset) ->
        {:ok, {preset, nil}, Map.delete(attrs, "motion")}

      {:ok, preset} when is_binary(preset) ->
        {:error, unknown_preset(preset)}

      _ ->
        {:ok, :keep, attrs}
    end
  end

  defp unknown_preset(preset),
    do:
      "Unknown motion preset #{inspect(preset)}; nothing was changed. Presets: #{Enum.join(Enum.sort(Map.keys(@presets)), ", ")}, none. Or pass {\"path\": [...]}."

  # Library params and scad defines merge key by key, so one slider value can change alone.
  defp merge_values(%Object{source: old}, %{"source" => %{} = new} = attrs) do
    same_type? = new["type"] in [nil, old["type"]]

    merged =
      if same_type? do
        Enum.reduce(~w(params defines), new, fn key, acc ->
          case {old[key], acc[key]} do
            {%{} = a, %{} = b} -> Map.put(acc, key, Map.merge(a, b))
            _ -> acc
          end
        end)
      else
        new
      end

    Map.put(attrs, "source", merged)
  end

  defp merge_values(_old, attrs), do: attrs

  defp write_code(_project, attrs, code, _old) when code in [nil, ""], do: {:ok, attrs}

  defp write_code(project, attrs, code, old) when is_binary(code) do
    source = Map.merge((old && old.source) || %{}, attrs["source"] || %{})

    cond do
      source["type"] not in [nil, "scad"] ->
        {:error, "`code` is only for scad sources; this object's source is #{source["type"]}."}

      true ->
        id = attrs["id"] || (old && old.id)
        file = source["file"] || "#{id}.scad"

        with {:ok, path} <- scad_path(project, file) do
          File.mkdir_p!(Path.dirname(path))
          File.write!(path, code)

          {:ok,
           Map.put(
             attrs,
             "source",
             Map.merge(attrs["source"] || %{}, %{"type" => "scad", "file" => file})
           )}
        end
    end
  end

  defp scad_path(project, file) do
    case Projects.safe_path(project, file) do
      {:ok, path} ->
        if Path.extname(path) == ".scad",
          do: {:ok, path},
          else: {:error, "source.file must end in .scad"}

      :error ->
        {:error, "source.file must be inside the project"}
    end
  end

  @scan_exts ~w(.obj .ply .glb .gltf .off .usdz .usd .3mf)

  # Mesh objects must be STL in mm with Z up, so a scan in another format is
  # normalized to .clay/objects/<id>.stl first, as the phone's import does.
  defp import_scan(project, %{"source" => %{"type" => "mesh", "file" => file}} = attrs, id)
       when is_binary(file) do
    with true <- String.downcase(Path.extname(file)) in @scan_exts,
         {:ok, input} <- Projects.safe_path(project, file),
         true <- File.exists?(input) || :missing,
         stl = Project.path(project, "objects/#{id}.stl"),
         glb = Project.path(project, "objects/#{id}.glb"),
         {:ok, input} <- loadable_mesh(project, input),
         {:ok, _} <- Cli.py(["normalize", "--input", input, "--out-stl", stl, "--out-glb", glb]),
         {:ok, rel} <- Projects.relative_path(project, stl) do
      {:ok, put_in(attrs, ["source", "file"], rel)}
    else
      false -> {:ok, attrs}
      {:error, msg} -> {:error, "Couldn't import #{file}: #{msg}"}
      _ -> {:error, "No such file in this project: #{file}"}
    end
  end

  defp import_scan(_project, attrs, _id), do: {:ok, attrs}

  defp loadable_mesh(project, path) do
    if String.downcase(Path.extname(path)) in ~w(.usdz .usd) do
      out = Project.path(project, "objects/src/#{Path.rootname(Path.basename(path))}.obj")

      with {:ok, %{"output" => output}} <-
             Cli.capture(["convert", "--input", path, "--output", out]),
           do: {:ok, output}
    else
      {:ok, path}
    end
  end

  # `wanted` is [{object id, anchor name}]; nil names need nothing. A file may
  # have just gained an anchor, so a miss re-renders once before giving up.
  defp anchors_for_pin(project, wanted) do
    wanted = for {id, name} <- wanted, id && name, do: {id, name}

    missing = fn anchors ->
      Enum.reject(wanted, fn {id, name} -> get_in(anchors, [id, name]) end)
    end

    anchors = Scene.cached_anchors(project)

    with [_ | _] <- missing.(anchors),
         {:ok, _, _} <- render(project),
         anchors = Scene.cached_anchors(project),
         [{id, name} | _] <- missing.(anchors) do
      published = anchors |> Map.get(id, %{}) |> Map.keys()

      {:error,
       "#{id} publishes no anchor #{inspect(name)} (it publishes: #{if published == [], do: "none", else: Enum.join(published, ", ")}). " <>
         "Add clay_anchor(\"#{name}\", [x, y, z]); to its .scad."}
    else
      [] -> {:ok, Scene.cached_anchors(project)}
      {:error, msg} -> {:error, "Render failed while reading anchors: #{msg}"}
    end
  end

  defp pin_transform(project, id, to, anchor, at, args, anchors) do
    scene = Scene.load(project)

    cond do
      is_nil(Scene.get(scene, id)) ->
        {:error, "No object #{id}. Objects: #{object_ids(project)}"}

      to && to in [id | descendants(scene, id)] ->
        {:error, "#{to} is #{id} or pinned under it; that would make a loop."}

      # Mate: the object's own anchor `at` lands on the parent's anchor, offset by
      # `transform`. Scene keeps it there as the anchor moves (docs/SCENES.md).
      at ->
        {:ok, full_transform(args["transform"] || %{})}

      is_map(args["transform"]) ->
        {:ok, full_transform(args["transform"])}

      args["keep_world_pose"] == false ->
        {:ok, Scene.get(scene, id).transform}

      true ->
        world = Scene.world_matrix(scene, id, anchors, 0.0)

        moved =
          Enum.map(
            scene.objects,
            &if(&1.id == id, do: %{&1 | parent: to, anchor: anchor, at: nil}, else: &1)
          )

        {:ok, Scene.local_from_world(%{scene | objects: moved}, id, world, anchors)}
    end
  end

  defp descendants(scene, id) do
    Enum.flat_map(Scene.children(scene, id), &[&1.id | descendants(scene, &1.id)])
  end

  defp full_transform(t), do: Map.merge(%{"translate" => [0, 0, 0], "rotate" => [0, 0, 0]}, t)

  defp params_target(scene, nil) do
    case Enum.filter(scene.objects, &(&1.role == "part")) do
      [part] -> {:ok, part}
      [] -> {:error, "No parts in the scene. Pass `object`."}
      parts -> {:error, "Several parts (#{Enum.map_join(parts, ", ", & &1.id)}). Pass `object`."}
    end
  end

  defp params_target(scene, id) do
    case Scene.get(scene, id) do
      nil -> {:error, "No object #{id}. Objects: #{Enum.map_join(scene.objects, ", ", & &1.id)}"}
      obj -> {:ok, obj}
    end
  end

  # A plugin made object has no sliders of its own: they are its root source's
  # (docs/PLUGINS.md 4.5.2).
  defp root_source(scene, %Object{id: id} = obj) do
    case Scene.sources_of(scene, id) do
      [] -> obj
      sources -> List.last(sources)
    end
  end

  defp part_target(scene, id), do: params_target(scene, blank(id))

  defp apply_params(project, %Object{source: %{"type" => "scad"}} = obj, values) do
    case Studio.set_params(project, values, obj.id) do
      :ok -> :ok
      {:error, msg} -> {:error, to_string(msg)}
    end
  end

  defp apply_params(project, %Object{source: %{"type" => "library"} = source} = obj, values) do
    params = Map.merge(source["params"] || %{}, values)

    with {:ok, _} <- Scene.update_object(project, obj.id, %{"source" => %{"params" => params}}),
         do: :ok
  end

  defp apply_params(project, %Object{source: %{"type" => "primitive"}} = obj, values) do
    with {:ok, _} <-
           Scene.update_object(project, obj.id, %{"source" => Map.take(values, ~w(size d h))}),
         do: :ok
  end

  # A traced tool's outline comes from the photo; how tall it lies, and whether it's that
  # thick all along (its sides, for the parallax correction), are its parameters.
  defp apply_params(project, %Object{source: %{"type" => "outline"}} = obj, values) do
    values =
      Map.new(values, fn {k, v} ->
        {k, if(k == "sides" and v in ["", "none"], do: nil, else: v)}
      end)

    if values != %{} and Enum.all?(values, &outline_param?/1) do
      with {:ok, _} <- Scene.update_object(project, obj.id, %{"source" => values}), do: :ok
    else
      {:error,
       "#{obj.id} is a traced outline; its parameters are thickness (mm above 0) and sides (#{Enum.map_join(@outline_sides, ", ", &inspect/1)} or null)."}
    end
  end

  defp apply_params(_project, obj, _values),
    do: {:error, "#{obj.id} is a #{obj.source["type"]} object; it has no parameters."}

  defp outline_param?({"thickness", t}), do: is_number(t) and t > 0
  defp outline_param?({"sides", sides}), do: is_nil(sides) or sides in @outline_sides
  defp outline_param?(_), do: false

  # Renders (unless `render: false`), applies a motion change to each of `ids`
  # (one id, a list, or nil), and answers with a summary and a look that
  # highlights them.
  @doc "Renders a normal main-design edit and returns its look."
  def changed(project, args, headline), do: after_change(project, args, headline, nil, :keep)

  defp after_change(project, args, headline, ids, motion) do
    render? = args["render"] != false
    ids = List.wrap(ids)

    with {:ok, notes} <- apply_motions(project, ids, motion) do
      headline = Enum.join(Enum.reject([headline | notes] ++ [play_hint(motion)], &is_nil/1), " ")

      cond do
        not render? ->
          case Assembly.sync_manifest(project) do
            {:ok, manifest} ->
              if project.area do
                Chat.broadcast(project.area.of, {:area, :rendered, project.area.id})
              else
                Chat.broadcast(Clay.Project.key(project), {:viewer, :scene, manifest})
              end

            :no_manifest ->
              :ok
          end

          # Open phones reload the outliner now; the viewer waits for the next render.
          Chat.broadcast(Clay.Project.key(project), {:project, :changed})
          text(headline <> " Not rendered (render: false).")

        true ->
          case render(project) do
            {:ok, summary, _} ->
              # A part is already what the eye goes to; highlighting it only hides its shading.
              scene = Scene.load(project)
              highlight = for id <- ids, obj = Scene.get(scene, id), obj.role != "part", do: id
              look_args = %{"highlight" => highlight, "t" => args["t"] || 0}

              case look(project, look_args) do
                {:ok, rel, image} ->
                  ok([
                    %{
                      type: "text",
                      text:
                        "#{headline}\n#{summary}#{assembly_note(project)}\n\nLook#{t_label(look_args)}: #{rel}"
                    },
                    image
                  ])

                {:error, msg} ->
                  text("#{headline}\n#{summary}#{assembly_note(project)}\n\n(no image: #{msg})")
              end

            {:error, msg} ->
              error("#{headline} But the render failed, so fix this first:\n#{msg}")
          end
      end
    else
      {:error, msg} -> error(msg)
    end
  end

  # The person plays a motion with the stage's Motion button, so the reply points there.
  defp play_hint(motion) when motion in [:keep, nil], do: nil
  defp play_hint(_motion), do: "The user plays it by tapping Motion under the model."

  defp apply_motions(_project, _ids, :keep), do: {:ok, []}

  defp apply_motions(project, ids, motion) do
    Enum.reduce_while(ids, {:ok, []}, fn id, {:ok, notes} ->
      case apply_motion(project, id, motion) do
        {:ok, note} -> {:cont, {:ok, notes ++ [note]}}
        {:error, msg} -> {:halt, {:error, msg}}
      end
    end)
  end

  defp apply_motion(project, id, nil) do
    with {:ok, _} <- Scene.update_object(project, id, %{"motion" => nil}),
         do: {:ok, "Motion removed."}
  end

  defp apply_motion(project, id, %{"path" => _} = motion) do
    with {:ok, _} <- Scene.update_object(project, id, %{"motion" => motion}),
         do: {:ok, "Motion set."}
  end

  defp apply_motion(project, id, {preset, distance}) do
    case Map.fetch(@presets, preset) do
      {:ok, {axis, sign}} ->
        with {:ok, extent, rot} <- world_extent(project, id, axis) do
          d = sign * if is_number(distance), do: abs(distance), else: extent + 10
          # Presets are world directions; the path lives in the object's own frame: R^T · d.
          local = for i <- 0..2, do: Float.round(Enum.at(rot, axis * 3 + i) * d * 1.0, 3)
          motion = %{"path" => [%{"translate" => local}]}

          with {:ok, _} <- Scene.update_object(project, id, %{"motion" => motion}),
               do:
                 {:ok,
                  "Motion #{preset}: #{num(abs(d))} mm, path #{vec(local)} in #{id}'s frame."}
        end

      :error ->
        {:error, unknown_preset(preset)}
    end
  end

  # The object's extent along a world axis and its world rotation rows, both at t = 0.
  defp world_extent(project, id, axis) do
    stale = refresh(project)
    scene = Scene.load(project)
    m = Scene.world_matrix(scene, id, Scene.cached_anchors(project), 0.0)

    case world_box(manifest_box(project, id), m) do
      nil ->
        {:error,
         "#{stale}#{id} has no rendered geometry yet, so the preset has no size to go by."}

      {lo, hi} ->
        [r00, r01, r02, _, r10, r11, r12, _, r20, r21, r22 | _] = m

        {:ok, Enum.at(hi, axis) - Enum.at(lo, axis),
         [r00, r01, r02, r10, r11, r12, r20, r21, r22]}
    end
  end

  ## Rendering and looking

  # `views: true` also writes Clay's default look to views.png and returns its path.
  defp render(project, opts \\ [views: false]) do
    started = System.monotonic_time(:millisecond)

    case Assembly.render(project, opts) do
      {:ok, result} ->
        ms = System.monotonic_time(:millisecond) - started
        {:ok, render_summary(project, result, ms), result[:views]}

      {:error, %{} = errors} when map_size(errors) > 0 ->
        {:error,
         Enum.map_join(errors, "\n\n", fn {id, log} -> "#{id}: #{String.trim(to_string(log))}" end)}

      {:error, other} ->
        {:error, to_message(other)}
    end
  end

  # Tools that read geometry render first: after `render: false` edits, or .scad edits
  # made with file tools, the last render is stale. Assembly re-renders only changed
  # objects. Drafts publish render progress; Main publishes only changed geometry.
  # Returns "" or a warning that the last good geometry is in use.
  defp refresh(project) do
    before = manifest(project)

    case render(project, views: false, broadcast: not is_nil(project.area)) do
      {:ok, _summary, _views} ->
        now = manifest(project)

        if is_nil(project.area) && now && (before || %{})["objects"] != now["objects"],
          do: Chat.broadcast(Clay.Project.key(project), {:viewer, :scene, now})

        ""

      {:error, msg} ->
        "! The scene doesn't render right now, so this uses the last good geometry:\n#{msg}\n\n"
    end
  end

  defp render_summary(project, result, ms) do
    info = result[:objects] || %{}
    scene = Scene.load(project)

    lines =
      for o <- (manifest(project) || %{})["objects"] || [] do
        r = info[o["id"]] || %{}
        size = get_in(o, ["bbox", "size"])

        mm3 = (r[:stats] || %{})["volume_mm3"]
        volume = if o["role"] == "part" and is_number(mm3), do: ", #{num(mm3 / 1000)} cm³"

        notes = Enum.map(Enum.take(r[:warnings] || [], 6), &("\n    ! " <> &1))

        echo =
          if o["role"] == "part",
            do:
              (r[:echo] || [])
              |> Enum.reject(&String.starts_with?(&1, "ECHO: clay_"))
              |> Enum.take(8)
              |> Enum.map(&("\n    " <> &1)),
            else: []

        "- #{o["id"]} (#{role_label(scene, o)}): #{if size, do: size_label(size) <> " mm", else: "no geometry"}#{volume}#{volumes_summary(project, scene, o["id"], r)}#{notes}#{echo}"
      end

    Enum.join(
      ["Rendered #{length(lines)} objects in #{Float.round(ms / 1000, 1)} s." | lines] ++
        include_warnings(project, scene),
      "\n"
    )
  end

  # A plugin's source renders but is never printed or shown (docs/PLUGINS.md 4.5.2).
  defp role_label(scene, %{"role" => "source", "id" => id}) do
    case Scene.get(scene, id) do
      %Object{} = src -> "source of #{Scene.owner(scene, src).id}, hidden"
      nil -> "source, hidden"
    end
  end

  defp role_label(_scene, %{"role" => "volume", "volume" => %{"kind" => kind, "of" => of}}),
    do: "#{kind} on #{of}"

  defp role_label(_scene, o), do: o["role"]

  # A part with volumes: what each one takes away or adds, then what changed
  # in them since the last bake. That is this render's news alone, so a later
  # render from cache doesn't repeat it.
  defp volumes_summary(project, scene, id, result) do
    case Volume.on(scene, id) do
      [] ->
        ""

      volumes ->
        effects =
          Map.merge(
            (read_sidecar(project, id) || %{})["volumes"] || %{},
            (read_sidecar(project, id <> ".zones") || %{})["volumes"] || %{}
          )

        amounts =
          for v <- volumes,
              %{} = effect <- [effects[v.id]],
              mm3 = effect["removed_mm3"] || effect["added_mm3"] || effect["covers_mm3"],
              do: "#{v.volume["kind"]} #{v.id} #{num(mm3)} mm³"

        news = Volume.changes(scene, Map.get(result, :changed, []))

        head = if amounts != [], do: "\n    volumes: #{Enum.join(amounts, ", ")}", else: ""
        head <> Enum.map_join(news, &("\n    ! " <> &1))
    end
  end

  # clay_negative and clay_anchor only exist when the file includes the generated library.
  defp include_warnings(project, scene) do
    for %Object{source: %{"type" => "scad", "file" => file}} = o <- scene.objects,
        {:ok, src} <- [File.read(Path.join(project.dir, file))],
        src =~ ~r/clay_(negative|anchor|fixture|object|holes|hardware)\s*\(/,
        not (src =~ ~r/include\s*<\s*\.clay\/clay\.scad\s*>/) do
      "! #{o.id}: #{file} calls clay_* modules but doesn't `include <.clay/clay.scad>`."
    end
  end

  defp look(project, args) do
    with {:ok, opts} <- look_opts(project, args), do: look_with(project, opts)
  end

  defp look_with(project, opts) do
    case Assembly.look(project, opts) do
      {:ok, path} -> {:ok, Path.relative_to(path, project.dir), image_content(path)}
      {:error, msg} -> {:error, to_message(msg)}
    end
  end

  defp look_opts(project, args) do
    t = num_or(args["t"], 0)
    fit = list_or_nil(args["fit"])

    with {:ok, section} <- section(project, args["section"], fit, t) do
      {:ok, look_opts(args, t, fit, section)}
    end
  end

  defp look_opts(args, t, fit, section) do
    zoom = if num_or(args["zoom"], 1) != 1, do: args["zoom"]
    center = if match?([_, _, _], args["center"]), do: args["center"]
    size = if is_number(args["size"]) and args["size"] > 0, do: args["size"]

    framing =
      %{}
      |> put_some("fit", fit)
      |> put_some("zoom", zoom)
      |> put_some("center", center)
      |> put_some("size", size)

    # Without views, Clay picks its own: four around the scene, or two facing a section.
    views =
      cond do
        is_number(args["azimuth"]) or is_number(args["elevation"]) ->
          az = num_or(args["azimuth"], -60)
          el = num_or(args["elevation"], 30)

          [
            Map.merge(
              %{
                "title" => "Az #{num(az)}, el #{num(el)}",
                "azimuth" => az,
                "elevation" => el,
                "ortho" => args["ortho"] == true
              },
              framing
            )
          ]

        names = list_or_nil(args["views"]) ->
          # A view may also come as an object ({"azimuth", "elevation", "title"}).
          Enum.map(names, fn
            %{} = view -> Map.merge(framing, view)
            name -> Map.put(framing, "preset", name)
          end)

        framing == %{} ->
          nil

        section ->
          Enum.map(section_views(section), &Map.merge(&1, framing))

        true ->
          Enum.map(@default_views, &Map.put(framing, "preset", &1))
      end

    {views, faced} = face_cut(views, section)

    [
      views: views,
      faced: faced,
      section: section,
      highlight: list_or_nil(args["highlight"]) || [],
      hide: list_or_nil(args["hide"]) || [],
      t: t,
      explode: num_or(args["explode"], 0),
      markers: args["markers"],
      extra: args["extra"]
    ]
  end

  # The views clay-py look picks for a section: straight at the cut face, and an iso from that side.
  defp section_views(%{"axis" => "z", "keep" => keep}) do
    below? = keep == "below"

    [
      %{"title" => "Section iso", "azimuth" => -60, "elevation" => if(below?, do: 50, else: -40)},
      %{
        "title" => "Cut face",
        "azimuth" => -90,
        "elevation" => if(below?, do: 90, else: -90),
        "ortho" => true
      }
    ]
  end

  defp section_views(%{"axis" => axis, "keep" => keep}) do
    az = %{"x" => 0, "y" => 90}[axis] + if(keep == "below", do: 0, else: 180)

    [
      %{
        "title" => "Section iso",
        "azimuth" => az + if(az == 180, do: 30, else: -30),
        "elevation" => 30
      },
      %{"title" => "Cut face", "azimuth" => az, "elevation" => 0, "ortho" => true}
    ]
  end

  # A section's cut face looks toward the side it cut away, so a view from the kept side
  # sees only that side's outside, and one along the cut plane sees the cut edge-on. The
  # first is mirrored across the plane, the second turned 30° toward the cut face, and the
  # text names both views.
  defp face_cut(views, %{"axis" => axis, "keep" => keep}) when is_list(views) do
    i = Enum.find_index(~w(x y z), &(&1 == axis))
    normal = List.replace_at([0, 0, 0], i, if(keep == "above", do: -1, else: 1))

    Enum.map_reduce(views, [], fn view, notes ->
      with {name, az, el, ortho} <- camera(view),
           {az, el, why} <- toward_cut(axis, normal, az, el) do
        title = view_name(az, el, ortho)
        turned = %{"title" => title, "azimuth" => az, "elevation" => el, "ortho" => ortho}

        {view |> Map.delete("preset") |> Map.merge(turned),
         notes ++ ["#{name} turned to #{title} to face the cut, since #{why}"]}
      else
        _ -> {view, notes}
      end
    end)
  end

  defp face_cut(views, _section), do: {views, []}

  # nil when the camera already sees the cut face.
  defp toward_cut(axis, normal, az, el) do
    d = direction(az, el)
    facing = d |> Enum.zip_with(normal, &*/2) |> Enum.sum()

    cond do
      facing < -0.02 ->
        {az, el} = mirror(axis, az, el)
        {az, el, "the kept side hid it from there"}

      facing <= 0.02 ->
        {s, c} = {:math.sin(:math.pi() / 6), :math.cos(:math.pi() / 6)}
        [x, y, z] = Enum.zip_with(d, normal, &(c * &1 + s * &2))
        {degrees(:math.atan2(y, x)), degrees(:math.asin(z)), "it looked along the cut plane"}

      true ->
        nil
    end
  end

  defp degrees(rad), do: Float.round(rad * 180 / :math.pi(), 1)

  defp camera(%{"preset" => name}) do
    case @view_cameras[String.downcase(to_string(name))] do
      {az, el, ortho} -> {name, az, el, ortho}
      nil -> nil
    end
  end

  defp camera(%{"azimuth" => az, "elevation" => el} = view)
       when is_number(az) and is_number(el),
       do: {view["title"] || "Az #{num(az)}, el #{num(el)}", az, el, view["ortho"] == true}

  defp camera(_view), do: nil

  # Where the camera sits, seen from what it looks at (as clay-py look places it).
  defp direction(az, el) do
    {a, e} = {az * :math.pi() / 180, el * :math.pi() / 180}
    [:math.cos(e) * :math.cos(a), :math.cos(e) * :math.sin(a), :math.sin(e)]
  end

  defp mirror("x", az, el), do: {wrap(180 - az), el}
  defp mirror("y", az, el), do: {wrap(-az), el}
  defp mirror("z", az, el), do: {az, -el}

  defp wrap(deg) when deg > 180, do: wrap(deg - 360)
  defp wrap(deg) when deg <= -180, do: wrap(deg + 360)
  defp wrap(deg), do: deg

  # A named view's title when the camera is one, else its angles.
  defp view_name(az, el, ortho) do
    case Enum.find(@view_cameras, fn {_name, {a, e, o}} -> a == az and e == el and o == ortho end) do
      {name, _camera} -> String.capitalize(name)
      nil -> "Az #{num(az)}, el #{num(el)}"
    end
  end

  defp section(_project, nil, _fit, _t), do: {:ok, nil}

  defp section(project, %{} = s, fit, t) do
    axis = if s["axis"] in ~w(x y z), do: s["axis"], else: "z"
    i = Enum.find_index(~w(x y z), &(&1 == axis))
    keep = if s["keep"] == "above", do: "above", else: "below"

    cond do
      is_binary(s["in"]) and is_number(s["offset"]) ->
        world_section(project, s["in"], i, s["offset"], keep, t)

      is_number(s["offset"]) ->
        {:ok, %{"axis" => axis, "offset" => s["offset"], "keep" => keep}}

      true ->
        offset =
          case scene_box(project, fit, t) do
            {lo, hi} -> Float.round((Enum.at(lo, i) + Enum.at(hi, i)) / 2, 2)
            nil -> 0
          end

        {:ok, %{"axis" => axis, "offset" => offset, "keep" => keep}}
    end
  end

  # A plane at `offset` along axis i of object `id`'s frame is a world plane when
  # that axis lies along a world axis j, as it does for a part hung by its seat
  # (turned a quarter about X): world j = m[j][i] · offset + m[j][3], and when
  # m[j][i] is -1 the kept side flips.
  defp world_section(project, id, i, offset, keep, t) do
    scene = Scene.load(project)

    with :ok <- exists(scene, id) do
      m = Scene.world_matrix(scene, id, Scene.cached_anchors(project), t)

      case Enum.find(0..2, &(abs(abs(Enum.at(m, 4 * &1 + i)) - 1) < 1.0e-6)) do
        nil ->
          {:error,
           "#{id} is turned so its #{Enum.at(~w(x y z), i)} axis lies along no world axis. Give `offset` as a world coordinate instead; `scene` shows each object's world box."}

        j ->
          sign = Enum.at(m, 4 * j + i)
          flip = %{"below" => "above", "above" => "below"}

          {:ok,
           %{
             "axis" => Enum.at(~w(x y z), j),
             "offset" => Float.round(sign * offset + Enum.at(m, 4 * j + 3), 3),
             "keep" => if(sign < 0, do: flip[keep], else: keep)
           }}
      end
    end
  end

  defp look_label(args, opts) do
    view =
      if is_number(args["azimuth"]) or is_number(args["elevation"]),
        do:
          "azimuth #{num(num_or(args["azimuth"], -60))}, elevation #{num(num_or(args["elevation"], 30))}",
        else:
          Enum.map_join(
            list_or_nil(args["views"]) ||
              if(args["section"], do: ["section iso", "cut face"], else: @default_views),
            ", ",
            &view_label/1
          )

    [
      "View: #{view}#{if args["ortho"] == true and is_number(args["azimuth"] || args["elevation"]), do: ", orthographic", else: ""}",
      if(args["fit"], do: "framing #{Enum.join(List.wrap(args["fit"]), ", ")}"),
      if(is_number(args["zoom"]) and args["zoom"] != 1, do: "zoom #{num(args["zoom"])}"),
      if(match?([_, _, _], args["center"]),
        do:
          "aimed at #{vec(args["center"])}#{if is_number(args["size"]), do: ", #{num(args["size"])} mm across", else: ""}"
      ),
      if(is_map(args["section"]), do: section_label(args["section"], opts[:section])),
      if(opts[:faced] not in [nil, []], do: Enum.join(opts[:faced], "; ")),
      if(args["highlight"], do: "highlighted #{Enum.join(List.wrap(args["highlight"]), ", ")}"),
      if(args["hide"], do: "hidden #{Enum.join(List.wrap(args["hide"]), ", ")}"),
      if(is_number(args["t"]) and args["t"] != 0, do: "t = #{num(args["t"])}"),
      if(is_number(args["explode"]) and args["explode"] != 0,
        do: "exploded x#{num(args["explode"])}"
      )
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("; ")
  end

  defp view_label(%{"title" => title}) when is_binary(title), do: title

  defp view_label(%{} = view),
    do:
      view["preset"] ||
        "azimuth #{num(num_or(view["azimuth"], -60))}, elevation #{num(num_or(view["elevation"], 30))}"

  defp view_label(view), do: to_string(view)

  defp section_label(s, resolved) do
    axis = if s["axis"] in ~w(x y z), do: s["axis"], else: "z"

    at =
      cond do
        is_binary(s["in"]) and resolved ->
          "#{axis} = #{num(s["offset"])} in #{s["in"]}'s frame (world #{resolved["axis"]} = #{num(resolved["offset"])}, keeping world #{resolved["axis"]} #{if resolved["keep"] == "above", do: ">=", else: "<="} #{num(resolved["offset"])})"

        is_number(s["offset"]) ->
          "#{axis} = #{num(s["offset"])}"

        resolved ->
          "the middle along #{axis} (world #{axis} = #{num(resolved["offset"])})"

        true ->
          "the middle along #{axis}"
      end

    side = if s["keep"] == "above", do: "larger", else: "smaller"
    "section at #{at}, keeping the #{side} #{axis} side"
  end

  defp t_label(%{"t" => t}) when is_number(t) and t != 0, do: " at t = #{num(t)}"
  defp t_label(_), do: ""

  defp emit_look_cue(project, args, opts, rel) do
    views = opts[:views] || []
    first = List.first(views) || %{}
    fit = List.wrap(args["fit"] || first["fit"]) |> Enum.filter(&is_binary/1)

    camera =
      %{}
      |> put_some("azimuth", first["azimuth"])
      |> put_some("elevation", first["elevation"])
      |> put_some("center", args["center"] || first["center"])
      |> put_some("size", args["size"] || first["size"])
      |> put_some("fit", if(fit != [], do: fit))

    label =
      cond do
        is_map(args["section"]) -> "Cross-section"
        is_binary(first["title"]) and first["title"] != "" -> first["title"]
        fit != [] -> "Close-up"
        true -> "Inspecting view"
      end

    result =
      %{label: label, camera: camera, image: Project.url(project, Path.join(project.dir, rel))}
      |> put_some(:t, if(is_number(args["t"]) and args["t"] != 0, do: args["t"]))

    Clay.Workpad.studio_emit(Clay.Workpad.studio_context(project), :look, fit, result)
  end

  ## Measuring

  defp measure_points(project, [x1, y1, z1] = p, [x2, y2, z2] = q) do
    d = [x2 - x1, y2 - y1, z2 - z1]
    dist = :math.sqrt(Enum.reduce(d, 0, &(&1 * &1 + &2)))

    Clay.Workpad.studio_emit(Clay.Workpad.studio_context(project), :measure, [], %{
      kind: "points",
      a: p,
      b: q,
      mm: Float.round(dist * 1.0, 2),
      label: "#{num(dist)} mm"
    })

    text(
      "#{vec(p)} to #{vec(q)}: #{num(dist)} mm (dx #{num(Enum.at(d, 0))}, dy #{num(Enum.at(d, 1))}, dz #{num(Enum.at(d, 2))})"
    )
  end

  defp measure_object(project, id, t) do
    scene = Scene.load(project)

    with %Object{} = obj <-
           Scene.get(scene, id) || {:error, "No object #{id}. Objects: #{object_ids(project)}"} do
      stale = refresh(project)
      anchors = Scene.cached_anchors(project)
      m = Scene.world_matrix(scene, id, anchors, t)
      box = manifest_box(project, id)

      anchor_lines =
        for {name, a} <- Map.get(anchors, id, %{}) do
          "  anchor #{name}: world #{vec(Math.transform_point(Math.multiply(m, a), [0, 0, 0]))}"
        end

      lines =
        case world_box(box, m) do
          {lo, hi} ->
            size = Enum.zip_with(hi, lo, &-/2)

            Clay.Workpad.studio_emit(Clay.Workpad.studio_context(project), :measure, [id], %{
              kind: "object",
              object: id,
              min: lo,
              max: hi,
              a: lo,
              b: hi,
              size: size,
              label: "#{size_label(size)} mm"
            })

            [
              "#{id} (#{obj.role}) at t = #{num(t)}: world box #{vec(lo)} to #{vec(hi)}, size #{size_label(size)} mm",
              "  own size #{size_label(box["size"])} mm, origin at world #{vec(Math.transform_point(m, [0, 0, 0]))}"
            ]

          nil ->
            ["#{id} has no rendered geometry."]
        end

      text(stale <> Enum.join(lines ++ anchor_lines, "\n"))
    else
      {:error, msg} -> error(msg)
    end
  end

  defp measure_gap(project, a, b, t) do
    scene = Scene.load(project)

    with :ok <- exists(scene, a),
         :ok <- exists(scene, b) do
      stale = refresh(project)
      anchors = Scene.cached_anchors(project)
      ma = Scene.world_matrix(scene, a, anchors, t)
      mb = Scene.world_matrix(scene, b, anchors, t)

      box_a = world_box(manifest_box(project, a), ma)
      box_b = world_box(manifest_box(project, b), mb)
      box_gap = box_gap_line(box_a, box_b)

      dir = Project.path(project, "out/measure/#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      spec = Path.join(dir, "spec.json")

      # Both placed at t, as one pair of clay-py fit (docs/SCENES.md, "Python CLIs").
      File.write!(
        spec,
        Jason.encode!(%{
          times: [t],
          objects: [
            %{id: a, role: "part", stl: Assembly.stl_path(project, a), frames: [ma]},
            %{id: b, role: "context", stl: Assembly.stl_path(project, b), frames: [mb]}
          ],
          pairs: [[b, a]]
        })
      )

      result = Cli.py(["fit", "--spec", spec, "--out-dir", dir])
      File.rm_rf(dir)

      case result do
        {:ok, %{"pairs" => [pair | _]}} ->
          overlap = num_or(pair["max_interference_mm3"], 0)
          gap = pair["min_clearance_mm"]
          {pt_a, pt_b} = gap_endpoints(box_a, box_b, pair["closest_point"])

          cue_fields =
            %{
              kind: "gap",
              objects: [a, b],
              a: pt_a,
              b: pt_b,
              gap_mm: gap,
              overlap_mm3: overlap,
              tone: if(overlap > 1, do: "fail", else: "pass"),
              label:
                if(overlap > 1,
                  do: "Overlap #{num(overlap)} mm³",
                  else: "#{num(num_or(gap, 0))} mm gap"
                )
            }
            |> put_some(:closest, pair["closest_point"])

          Clay.Workpad.studio_emit(
            Clay.Workpad.studio_context(project),
            :measure,
            [a, b],
            cue_fields
          )

          surface =
            if overlap > 1,
              do: "#{a} and #{b} overlap: #{num(overlap)} mm³ of interference",
              else:
                "smallest gap between #{a} and #{b}: #{num(num_or(gap, 0))} mm#{if pair["closest_point"], do: " near " <> vec(pair["closest_point"]), else: ""}"

          text("#{stale}At t = #{num(t)}: #{surface}.\n#{box_gap}")

        {:ok, _} ->
          text("#{stale}At t = #{num(t)}: #{box_gap}")

        {:error, msg} ->
          text("#{stale}At t = #{num(t)}: #{box_gap}\n(surface gap unavailable: #{msg})")
      end
    else
      {:error, msg} -> error(msg)
    end
  end

  defp gap_endpoints({alo, ahi}, {blo, bhi}, closest) do
    case closest do
      [_, _, _] = pt ->
        {clamp_point(pt, alo, ahi), clamp_point(pt, blo, bhi)}

      _ ->
        ca = Enum.zip_with(alo, ahi, &((&1 + &2) / 2))
        cb = Enum.zip_with(blo, bhi, &((&1 + &2) / 2))
        {clamp_point(cb, alo, ahi), clamp_point(ca, blo, bhi)}
    end
  end

  defp gap_endpoints(_, _, [_, _, _] = pt), do: {pt, pt}
  defp gap_endpoints(_, _, _), do: {nil, nil}

  defp clamp_point(pt, lo, hi) do
    Enum.zip_with([pt, lo, hi], fn [v, l, h] -> max(l, min(h, v)) end)
  end

  defp exists(scene, id) do
    if Scene.get(scene, id),
      do: :ok,
      else: {:error, "No object #{id}. Objects: #{Enum.map_join(scene.objects, ", ", & &1.id)}"}
  end

  defp box_gap_line({alo, ahi}, {blo, bhi}) do
    gaps =
      for {axis, i} <- Enum.with_index(~w(x y z)) do
        [a0, a1, b0, b1] = Enum.map([alo, ahi, blo, bhi], &Enum.at(&1, i))
        gap = max(b0 - a1, a0 - b1)

        if gap >= 0,
          do: "#{axis} gap #{num(gap)}",
          else: "#{axis} overlap #{num(min(a1, b1) - max(a0, b0))}"
      end

    "Bounding boxes: " <> Enum.join(gaps, ", ") <> " mm."
  end

  defp box_gap_line(_, _), do: "Bounding boxes: unknown (not rendered)."

  ## Scene text

  defp scene_text(project) do
    scene = Scene.load(project)
    anchors = Scene.cached_anchors(project)
    library = Map.new(library_index(), &{&1["name"], &1})

    {texts, _seen} =
      scene
      |> tree()
      |> Enum.map_reduce(%{}, fn {obj, depth}, seen ->
        project
        |> object_text(scene, obj, depth, anchors, library)
        |> shared_params(obj.id, seen)
      end)

    body = Enum.join(texts, "\n")

    # A parent that hasn't rendered yet has published nothing, so only rendered parents count.
    warnings =
      for(
        {id, parent, anchor} <- Scene.missing_anchors(scene, anchors),
        manifest_box(project, parent),
        do:
          "! #{id} is pinned to #{parent}@#{anchor}, but #{parent} doesn't publish #{anchor} (as of the last render)."
      ) ++
        for {id, at} <- Scene.missing_mates(scene, anchors), manifest_box(project, id) do
          "! #{id} is mated by its own anchor #{at}, but it doesn't publish #{at} (as of the last render)."
        end

    [
      "Scene of #{project.slug}, #{length(scene.objects)} objects. mm, degrees, Z up, bed at z = 0. Last render: #{last_render(project)}.",
      if(scene.error,
        do: "! " <> broken_scene(scene.error)
      ),
      if(body == "", do: "(empty: add_object to start)", else: body)
      | broken_joint_lines(scene) ++ warnings
    ]
    |> Kernel.++(assembly_lines(project, scene, anchors))
    |> Kernel.++(Clay.Plugins.scene_lines(project, scene))
    |> Kernel.++([@negative_hint])
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
  end

  # Joints, what nothing holds, what to buy and whether the assembly was
  # checked, once the scene is an assembly (docs/ASSEMBLY.md 6).
  defp assembly_lines(project, scene, anchors) do
    if Mechanics.applies?(scene) do
      joints =
        case Joints.describe(scene) do
          [] -> ["Joints: none yet. Every part needs one (the joint tool)."]
          lines -> ["Joints (#{length(lines)}):" | Enum.map(lines, &("- " <> &1))]
        end

      unheld =
        case Joints.unheld(scene) do
          [] ->
            []

          ids ->
            [
              "! Not held by any joint: #{Enum.map_join(ids, ", ", fn {id, role} -> "#{id} (#{role})" end)}."
            ]
        end

      bom =
        case Hardware.Bom.lines(scene, anchors) do
          [] ->
            "Hardware to buy: none."

          lines ->
            "Hardware to buy: " <>
              Enum.map_join(lines, "; ", &"#{&1["count"]} × #{&1["title"]}") <> "."
        end

      joints ++ unheld ++ [bom, assembly_status(project)]
    else
      []
    end
  end

  defp assembly_status(project) do
    case Mechanics.report(project) do
      nil ->
        "Assembly never checked: run check_assembly."

      %{"stale" => true} ->
        "! Assembly not checked since the last change: run check_assembly."

      report ->
        "Assembly checked: #{Clay.Mechanics.Text.headline(report)}"
    end
  end

  # The line after a change's render, while the assembly isn't checked (docs/ASSEMBLY.md 6).
  defp assembly_note(project) do
    with true <- Mechanics.applies?(Scene.load(project)),
         report <- Mechanics.report(project),
         true <- report == nil or report["stale"] == true do
      "\nAssembly not checked since this change: run check_assembly next."
    else
      _ -> ""
    end
  end

  defp tree(scene) do
    ids = MapSet.new(scene.objects, & &1.id)

    scene.objects
    |> Enum.filter(&(is_nil(&1.parent) or not MapSet.member?(ids, &1.parent)))
    |> Enum.flat_map(&subtree(scene, &1, 0, MapSet.new()))
  end

  defp subtree(scene, obj, depth, seen) do
    if MapSet.member?(seen, obj.id) do
      []
    else
      seen = MapSet.put(seen, obj.id)

      [
        {obj, depth}
        | Enum.flat_map(Scene.children(scene, obj.id), &subtree(scene, &1, depth + 1, seen))
      ]
    end
  end

  defp object_text(project, scene, %Object{} = o, depth, anchors, library) do
    pad = String.duplicate("  ", depth)
    box = manifest_box(project, o.id)
    world = safe_world(scene, o.id, anchors)

    mate = if o.at, do: ", mated by its own anchor #{o.at}", else: ""

    pose =
      if o.parent,
        do:
          "on #{o.parent}#{if o.anchor, do: " at anchor " <> o.anchor}#{mate}, #{transform_label(o.transform)}",
        else: "root#{mate}, #{transform_label(o.transform)}"

    geometry =
      case {box, world && world_box(box, world)} do
        {%{"size" => size}, {lo, hi}} ->
          "size #{size_label(size)}; world box #{vec(lo)} to #{vec(hi)}"

        _ ->
          "not rendered yet"
      end

    [
      "#{pad}- #{o.id} \"#{o.name}\": #{role_text(scene, o)}, #{source_label(o.source)}#{fit_label(project, scene, o)}#{cuts_label(project, o)}#{volumes_label(scene, o)}#{if o.visible == false, do: " (hidden)", else: ""}",
      "#{pad}    #{pose}",
      if(o.role == "fixture" or o.motion,
        do:
          "#{pad}    clearance #{num(o.clearance || Object.default_clearance())}, motion #{motion_label(o.motion)}"
      ),
      "#{pad}    #{geometry}",
      volume_lines(pad, project, scene, o, anchors),
      laser_line(pad, project, o),
      anchors_line(pad, Map.get(anchors, o.id, %{}), held_anchors(scene, o)),
      params_line(pad, project, o, library)
    ]
    |> List.flatten()
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
  end

  defp role_text(scene, %Object{role: "volume"} = v),
    do: "volume #{v.volume["kind"]} on #{Volume.of(scene, v)}"

  defp role_text(_scene, %Object{role: role}), do: role

  # How much a fit carve grows, from the measured fit of its part's material.
  defp fit_label(project, scene, %Object{role: "volume", volume: %{"fit" => fit}} = v) do
    %{g: g, hole: hole, source: source} = Volume.gap(project, scene, v)

    diameter =
      if v.source["shape"] == "cylinder" and hole != 0,
        do: " and #{num(hole)} mm on the diameter",
        else: ""

    ", #{fit} fit (+#{num(g)} mm a side#{diameter}, #{if source == :measured, do: "measured", else: "the default"})"
  end

  defp fit_label(_project, _scene, %Object{role: "volume", volume: %{"kind" => "carve"}}),
    do: ", exact size"

  defp fit_label(
         _project,
         _scene,
         %Object{role: "volume", volume: %{"kind" => "settings", "settings" => s}}
       )
       when is_map(s) do
    formatted =
      s
      |> Volume.format_settings()
      |> Enum.sort()
      |> Enum.map_join(", ", fn {k, v} -> "#{k} #{v}" end)

    if formatted == "", do: "", else: ", #{formatted}"
  end

  defp fit_label(_project, _scene, _o), do: ""

  # A part's volumes, with those its plugin sources carry: its STL holds them
  # all. "; volumes: carves stand_hole; adds stand_block; print settings stand_stronger",
  # kinds in the order this build lists them.
  defp volumes_label(scene, %Object{role: "part", id: id}) do
    case Volume.on(scene, id) ++ Volume.on_sources(scene, id) do
      [] ->
        ""

      volumes ->
        by_kind = Enum.group_by(volumes, & &1.volume["kind"], & &1.id)

        "; volumes: " <>
          Enum.map_join(
            for(kind <- Volume.kinds(), ids = by_kind[kind], do: {kind, ids}),
            "; ",
            fn {kind, ids} -> "#{volume_kind_plural(kind)} #{Enum.join(ids, ", ")}" end
          )
    end
  end

  defp volumes_label(_scene, _o), do: ""

  defp volume_kind_plural("carve"), do: "carves"
  defp volume_kind_plural("add"), do: "adds"
  defp volume_kind_plural("settings"), do: "print settings"
  defp volume_kind_plural("supports"), do: "supports"
  defp volume_kind_plural("no_supports"), do: "no supports"
  defp volume_kind_plural(other), do: other

  # A volume's seat in its part's frame and what its last bake or coverage check did,
  # then, on a scad part (geometry kinds only), the line that writes it into the code.
  defp volume_lines(pad, project, scene, %Object{role: "volume"} = v, anchors) do
    part = Scene.get(scene, Volume.of(scene, v))
    [seat | _] = Scene.relative_frames(scene, v.id, part.id, anchors, 1)

    sidecar_id = if Volume.zone?(v), do: v.parent <> ".zones", else: v.parent
    effect = get_in(read_sidecar(project, sidecar_id) || %{}, ["volumes", v.id])

    warnings =
      for w <- (manifest_row(project, v.id) || %{})["warnings"] || [],
          clause = w |> String.split(": ") |> hd() |> String.trim_trailing("."),
          do: "; ! " <> lower_first(clause)

    [
      "#{pad}    in #{part.id}'s frame: #{transform_label(Math.decompose(seat))}; #{baked(v, effect)}#{Enum.join(warnings)}",
      if(Volume.geometry?(v), do: as_code(pad, project, scene, v, part, seat, effect))
    ]
  end

  defp volume_lines(_pad, _project, _scene, _o, _anchors), do: nil

  defp baked(%Object{volume: %{"kind" => "add"}}, %{"added_mm3" => mm3}),
    do: "adds #{num(mm3)} mm³"

  defp baked(%Object{volume: %{"kind" => "add"}}, _effect), do: "not added yet"

  defp baked(%Object{volume: %{"kind" => kind}}, %{"covers_mm3" => mm3})
       when kind in ~w(settings supports no_supports),
       do: "covers #{num(mm3)} mm³"

  defp baked(%Object{volume: %{"kind" => kind}}, _effect)
       when kind in ~w(settings supports no_supports),
       do: "not checked yet"

  defp baked(_carve, %{"removed_mm3" => mm3}), do: "removes #{num(mm3)} mm³"
  defp baked(_carve, _effect), do: "not carved yet"

  # Pinned, the line follows the anchor: the agent writes it under the
  # transform the code gives that anchor, so the hole keeps following the
  # sliders. Unpinned, it is the seat itself. An add joins the body before
  # the code's cuts, so they still cut it; one that stops at a cut stays a
  # volume, since in code it would fill that cut.
  defp as_code(
         pad,
         project,
         scene,
         v,
         %Object{source: %{"type" => "scad", "file" => file}},
         seat,
         effect
       ) do
    add? = v.volume["kind"] == "add"

    if add? and match?(%{"trimmed_by" => [_ | _]}, effect) do
      "#{pad}    as code: none: it stops at a pocket or hole the code cut, so it stays a volume"
    else
      body = Sources.primitive_body(v.source, Volume.gap(project, scene, v))

      body =
        if v.source["shape"] in ~w(cylinder sphere),
          do: String.replace_suffix(body, ");", ", $fa = 3, $fs = 0.5);"),
          else: body

      joined = if add?, do: ", unioned with the body before its cuts", else: ""

      case v.anchor do
        nil ->
          "#{pad}    as code#{joined}: multmatrix(#{scad_matrix(seat)}) #{body}"

        anchor ->
          local = Math.from_transform(v.transform)

          "#{pad}    as code, at anchor #{anchor}#{joined}: <where #{file} places clay_anchor #{inspect(anchor)}> multmatrix(#{scad_matrix(local)}) #{body}"
      end
    end
  end

  defp as_code(_pad, _project, _scene, _v, _part, _seat, _effect), do: nil

  defp scad_matrix(m) do
    rows =
      for row <- Enum.chunk_every(m, 4), do: "[" <> Enum.map_join(row, ",", &scad_num/1) <> "]"

    "[" <> Enum.join(rows, ",") <> "]"
  end

  defp scad_num(x) do
    r = Float.round(x * 1.0, 6)

    if r == trunc(r),
      do: Integer.to_string(trunc(r)),
      else: :erlang.float_to_binary(r, [:compact, decimals: 6])
  end

  # The anchors of `o` that its volumes are pinned to, so a rewrite keeps them.
  # A carve its plugin source carries is pinned to the source's anchor, which
  # the part inherits under the same name.
  defp held_anchors(scene, %Object{role: "part", id: id}) do
    (Volume.on(scene, id) ++ Volume.on_sources(scene, id))
    |> Enum.filter(&is_binary(&1.anchor))
    |> Enum.group_by(& &1.anchor, & &1.id)
  end

  defp held_anchors(_scene, _o), do: %{}

  # A laser part: what it is cut from, the sheet as measured or nominal, and its layers.
  defp laser_line(pad, project, %Object{laser: %{"material" => id} = laser} = o) do
    if Clay.Laser.part?(o) do
      sheet = Clay.Laser.sheet(project, id)
      title = (Clay.Laser.material(id) || %{})["title"] || id

      layers =
        case File.read(Clay.Laser.layers_path(project, o.id)) do
          {:ok, json} ->
            stats = Jason.decode!(json)["stats"] || %{}

            "; #{stats["pieces"]} piece(s), #{stats["cut_length_mm"]} mm cut, #{stats["score_length_mm"]} mm scored, #{stats["engrave_area_mm2"]} mm² engraved"

          _ ->
            ""
        end

      "#{pad}    laser cut from #{title}, #{sheet["thickness"]} mm (#{if sheet["source"] == "measured", do: "measured", else: "nominal"}), kerf #{sheet["kerf"]} mm#{if laser["sheet"], do: ", sheet " <> laser["sheet"]}#{if laser["test"], do: ", test cut"}#{layers}"
    end
  end

  defp laser_line(_pad, _project, _o), do: nil

  # Parts cut from one .scad file share its sliders: list them once.
  @params_line ~r/^(\s*)params, the user's sliders for \S+ in the Tune tab: (.*)$/m

  defp shared_params(text, id, seen) do
    case Regex.run(@params_line, text) do
      [line, pad, params] ->
        case seen do
          %{^params => first} ->
            {String.replace(text, line, "#{pad}params: the same sliders as #{first}"), seen}

          _ ->
            {text, Map.put(seen, params, id)}
        end

      nil ->
        {text, seen}
    end
  end

  defp safe_world(scene, id, anchors) do
    Scene.world_matrix(scene, id, anchors, 0.0)
  rescue
    ArgumentError -> nil
  end

  defp anchors_line(_pad, anchors, _held) when map_size(anchors) == 0, do: nil

  defp anchors_line(pad, anchors, held) do
    "#{pad}    anchors: " <>
      Enum.map_join(anchors, "; ", fn {name, m} ->
        holds = if ids = held[name], do: " (holds #{Enum.join(ids, ", ")})", else: ""
        "#{name} #{transform_label(Math.decompose(m))}#{holds}"
      end)
  end

  defp params_line(pad, project, %Object{source: %{"type" => "scad"}} = o, _library) do
    case Studio.params(project, o.id) do
      [] ->
        nil

      params ->
        "#{pad}    params, the user's sliders for #{o.id} in the Tune tab: " <>
          Enum.map_join(params, "; ", fn p ->
            range =
              if p.min != nil and p.max != nil, do: " [#{num(p.min)}..#{num(p.max)}]", else: ""

            "#{p.name} = #{param_value(p.value)}#{range}"
          end)
    end
  rescue
    _ -> nil
  end

  defp params_line(
         pad,
         _project,
         %Object{source: %{"type" => "library", "name" => name} = s} = o,
         library
       ) do
    defaults =
      for {k, v} <- get_in(library, [name, "params"]) || %{}, into: %{}, do: {k, v["default"]}

    values = Map.merge(defaults, s["params"] || %{})

    if values == %{},
      do: nil,
      else:
        "#{pad}    params, the fields in #{o.id}'s Objects panel: " <>
          Enum.map_join(values, "; ", fn {k, v} -> "#{k} = #{param_value(v)}" end)
  end

  defp params_line(_pad, _project, _o, _library), do: nil

  defp param_value(nil), do: "null"
  defp param_value(v) when is_number(v), do: num(v)
  defp param_value(v) when is_binary(v), do: inspect(v)
  defp param_value(v), do: inspect(v)

  # Literal clay_negative("id") calls, plus a template's `holds` list.
  defp cuts_label(project, %Object{role: "part", source: %{"type" => "scad", "file" => file}}) do
    literal =
      case File.read(Path.join(project.dir, file)) do
        {:ok, src} ->
          ~r/clay_negative\s*\(\s*"([a-z0-9_]+)"/ |> Regex.scan(src, capture: :all_but_first)

        _ ->
          []
      end

    held =
      case holds(project, file) do
        {:ok, ids} -> ids
        :none -> []
      end

    case Enum.uniq(List.flatten(literal) ++ held) do
      [] -> ""
      ids -> ", cuts clay_negative of " <> Enum.join(ids, ", ")
    end
  end

  defp cuts_label(_project, _o), do: ""

  defp and_its([]), do: ""
  defp and_its([id]), do: " and its volume #{id}"
  defp and_its(ids), do: " and its volumes #{Enum.join(ids, ", ")}"

  defp source_label(%{"type" => "scad", "file" => file} = s),
    do:
      "scad #{file}#{if s["defines"] not in [nil, %{}], do: " " <> Jason.encode!(s["defines"]), else: ""}"

  defp source_label(%{"type" => "library", "name" => name} = s),
    do:
      "library #{name}#{if s["params"] not in [nil, %{}], do: " " <> Jason.encode!(s["params"]), else: ""}"

  defp source_label(%{"type" => "primitive", "shape" => "box", "size" => size}),
    do: "box #{size_label(size)}"

  defp source_label(%{"type" => "primitive", "shape" => "cylinder"} = s),
    do: "cylinder d #{num(s["d"])} h #{num(s["h"])}"

  defp source_label(%{"type" => "primitive", "shape" => "sphere"} = s),
    do: "sphere d #{num(s["d"])}"

  defp source_label(%{"type" => "mesh", "file" => file}), do: "mesh #{file}"

  defp source_label(%{"type" => "outline", "points" => points} = s) do
    holes = length(s["holes"] || [])

    "traced outline of #{length(points)} points#{if holes > 0, do: " with #{holes} holes"}, #{num(s["thickness"] || 10)} mm thick#{if s["sides"], do: ", #{s["sides"]} sides"}"
  end

  defp source_label(other), do: Jason.encode!(other)

  defp motion_label(%{"path" => path}) when is_list(path) do
    Enum.map_join(path, " then ", fn k ->
      [
        k["translate"] && "move #{vec(k["translate"])}",
        k["rotate"] && "rotate #{vec(k["rotate"])}"
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.join(" ")
    end)
  end

  defp motion_label(_), do: "none (set_motion)"

  defp transform_label(t) do
    tr = Map.get(t, "translate", [0, 0, 0])
    rot = Map.get(t, "rotate", [0, 0, 0])

    case {Enum.all?(tr, &(&1 == 0)), Enum.all?(rot, &(&1 == 0))} do
      {true, true} -> "no offset"
      {false, true} -> "translate #{vec(tr)}"
      {true, false} -> "rotate #{vec(rot)}"
      _ -> "translate #{vec(tr)} rotate #{vec(rot)}"
    end
  end

  defp object_ids(project),
    do: project |> Scene.load() |> Map.fetch!(:objects) |> Enum.map_join(", ", & &1.id)

  ## Manifest and geometry

  defp manifest(project) do
    case Assembly.manifest(project) do
      {:ok, %{} = m} -> m
      %{} = m -> m
      _ -> nil
    end
  end

  defp manifest_row(project, id) do
    with %{} = m <- manifest(project),
         do: Enum.find(m["objects"] || [], &(&1["id"] == id))
  end

  # An object's last render sidecar; a carved part's holds what each carve did.
  defp read_sidecar(project, id) do
    with {:ok, body} <- File.read(Path.rootname(Assembly.stl_path(project, id)) <> ".json"),
         {:ok, %{} = meta} <- Jason.decode(body),
         do: meta,
         else: (_ -> nil)
  end

  defp manifest_box(project, id) do
    with %{} = m <- manifest(project),
         %{"bbox" => %{} = box} <- Enum.find(m["objects"] || [], &(&1["id"] == id)) do
      box
    else
      _ -> nil
    end
  end

  defp world_box(%{"min" => [x0, y0, z0], "max" => [x1, y1, z1]}, m) when is_list(m) do
    points =
      for x <- [x0, x1], y <- [y0, y1], z <- [z0, z1], do: Math.transform_point(m, [x, y, z])

    {Enum.reduce(points, &Enum.zip_with(&1, &2, fn a, b -> min(a, b) end)),
     Enum.reduce(points, &Enum.zip_with(&1, &2, fn a, b -> max(a, b) end))}
  end

  defp world_box(_box, _m), do: nil

  # Union of the world boxes of `ids` (default: every visible object) at t.
  defp scene_box(project, ids, t) do
    scene = Scene.load(project)
    anchors = Scene.cached_anchors(project)

    boxes =
      for o <- scene.objects,
          if(ids, do: o.id in ids, else: o.visible != false and o.role != "reference"),
          box = world_box(manifest_box(project, o.id), safe_world_at(scene, o.id, anchors, t)),
          box != nil,
          do: box

    case boxes do
      [] ->
        nil

      _ ->
        {boxes
         |> Enum.map(&elem(&1, 0))
         |> Enum.reduce(&Enum.zip_with(&1, &2, fn a, b -> min(a, b) end)),
         boxes
         |> Enum.map(&elem(&1, 1))
         |> Enum.reduce(&Enum.zip_with(&1, &2, fn a, b -> max(a, b) end))}
    end
  end

  defp safe_world_at(scene, id, anchors, t) do
    Scene.world_matrix(scene, id, anchors, t)
  rescue
    ArgumentError -> nil
  end

  defp jobs_line(nil), do: ""
  defp jobs_line(""), do: "Jobs: none\n"
  defp jobs_line(jobs), do: "Jobs: \n" <> jobs <> "\n"

  defp last_render(project) do
    case File.stat(Project.path(project, "out/scene.json"), time: :posix) do
      {:ok, %{mtime: mtime}} -> "#{ago(System.os_time(:second) - mtime)} ago"
      _ -> "never"
    end
  end

  defp ago(s) when s < 90, do: "#{s} s"
  defp ago(s) when s < 5400, do: "#{div(s, 60)} min"
  defp ago(s) when s < 172_800, do: "#{div(s, 3600)} h"
  defp ago(s), do: "#{div(s, 86_400)} days"

  ## Fit

  defp pair_status(pair), do: pair["status"] || "ok"

  defp pair_line(pair, number) do
    where = if pair["closest_point"], do: " near #{vec(pair["closest_point"])}", else: ""
    overlap = num_or(pair["max_interference_mm3"], 0)

    detail =
      if overlap > 0,
        do: "interference #{num(overlap)} mm³ at t = #{num(num_or(pair["worst_t"], 0))}; ",
        else: ""

    "#{if number, do: "#{number}.", else: "-"} #{pair["other"]} vs #{pair["part"]}: #{pair_status(pair)}, " <>
      "#{detail}min clearance #{num(num_or(pair["min_clearance_mm"], 0))} mm at t = 0#{where}"
  end

  # Fixtures that stick up out of the part carving them, at rest. check_fit can't see
  # it, and a tool meant to sit in a pocket often ends up standing on end, half out.
  defp standing_proud(project) do
    negatives = (manifest(project) || %{})["negatives"] || []

    for %{"part" => part, "fixture" => fixture} <- negatives,
        {_, [_, _, part_top]} <- [scene_box(project, [part], 0)],
        {_, [_, _, top]} <- [scene_box(project, [fixture], 0)],
        top - part_top > 0.5,
        uniq: true,
        do: %{part: part, fixture: fixture, height: top - part_top}
  end

  defp standing_proud_lines(proud) do
    rows =
      Enum.map(proud, fn row ->
        "- #{row.fixture} stands #{num(row.height)} mm above the top of #{row.part}"
      end)

    case rows do
      [] ->
        []

      _ ->
        rows ++
          [
            "That's right for a tool held by one end (a drill by its collar, a ruler in a slot). A tool in a pocket sits below the top: grow the part, or turn the tool to lie lower."
          ]
    end
  end

  # The middle of the collision volume when there is one, else the closest point.
  defp problem_spot(pair) do
    with path when is_binary(path) <- pair["collision_stl"],
         %{bbox: %{min: lo, max: hi}} <- Clay.Assembly.Stl.stats(path) do
      Enum.zip_with(lo, hi, &((&1 + &2) / 2))
    else
      _ -> if match?([_, _, _], pair["closest_point"]), do: pair["closest_point"]
    end
  end

  ## Library

  defp library_index do
    path = Application.app_dir(:clay, "priv/library/index.json")

    with {:ok, json} <- File.read(path),
         {:ok, items} when is_list(items) <- Jason.decode(json) do
      items
    else
      _ -> []
    end
  end

  defp library_text do
    case library_index() do
      [] ->
        "The library is empty."

      items ->
        Enum.map_join(items, "\n\n", fn item ->
          params =
            (item["params"] || %{})
            |> Enum.map_join("\n", fn {name, p} ->
              "    #{name} = #{param_value(p["default"])}#{if p["description"], do: ": " <> p["description"], else: ""}"
            end)

          "#{item["name"]} (#{item["role"]}): #{item["title"]}. #{item["description"]}#{if item["notes"], do: " " <> item["notes"], else: ""}\n#{params}"
        end)
    end
  end

  ## Templates and the mat

  defp templates_text do
    case Templates.list() do
      [] ->
        "No templates are installed."

      items ->
        "new_part copies a template into the project directory as <id>.scad, the part's file from then on.\n\n" <>
          Enum.map_join(items, "\n\n", fn item ->
            params =
              (item["params"] || %{})
              |> Enum.map_join("\n", fn {name, p} ->
                "    #{name} = #{param_value(p["default"])}#{if p["description"], do: ": " <> p["description"], else: ""}"
              end)

            "#{item["name"]}: #{item["title"]}. #{item["description"]}#{if item["notes"], do: " " <> item["notes"], else: ""}\n#{params}"
          end)
    end
  end

  defp mat do
    links =
      for {paper, name} <- [{"letter", "Letter"}, {"a4", "A4"}] do
        with {:ok, url} <- Tracing.mat_path(paper),
             do: {:ok, "- #{name}: [#{Path.basename(url)}](#{url})"}
      end

    case Enum.find(links, &match?({:error, _}, &1)) do
      nil ->
        text("""
        The Clay mat, to print once and reuse (links on the Clay app; the Media tab's "Trace tools on the Clay mat" card has them too):
        #{Enum.map_join(links, "\n", &elem(&1, 1))}
        The card has these tips too, so your reply can point there and give only the ones that matter most:
        - Print at 100%, not "fit to page", then check the 100 mm scale bar with a ruler.
        - Lay the tools flat inside the markers, a finger's width apart and clear of the markers.
        - Photograph from straight above with 2x zoom from about 50 cm, the whole page in the frame, in even light without hard shadows. Closer or tilted, thick tools trace too big.
        - White, light-grey and bare aluminium tools don't stand out from the paper: measure those instead.
        - Send the photo here; then call `trace` on it.\
        """)

      {:error, msg} ->
        error(to_message(msg))
    end
  end

  ## Formatting

  defp num(n) when is_integer(n), do: Integer.to_string(n)

  defp num(n) when is_float(n) do
    r = Float.round(n, 2)

    if r == trunc(r),
      do: Integer.to_string(trunc(r)),
      else: :erlang.float_to_binary(r, [:compact, decimals: 2])
  end

  defp num(other), do: inspect(other)

  defp lower_first(<<c::utf8, rest::binary>>), do: String.downcase(<<c::utf8>>) <> rest

  defp vec(list) when is_list(list), do: "[" <> Enum.map_join(list, ", ", &num/1) <> "]"
  defp vec(other), do: inspect(other)

  defp size_label(list) when is_list(list), do: Enum.map_join(list, " x ", &num/1)
  defp size_label(other), do: inspect(other)

  defp put_some(map, _key, nil), do: map
  defp put_some(map, key, value), do: Map.put(map, key, value)

  defp num_or(n, _default) when is_number(n), do: n
  defp num_or(_n, default), do: default

  defp list_or_nil([_ | _] = list), do: list
  defp list_or_nil(_), do: nil

  defp blank(v) when v in [nil, "", "null"], do: nil
  defp blank(v), do: v

  defp to_message(msg) when is_binary(msg), do: msg

  defp to_message(%{} = map),
    do:
      map[:message] || map["message"] || map[:log] || map["log"] ||
        inspect(map, pretty: true, limit: 50)

  defp to_message(other), do: inspect(other)

  defp image_content(path) do
    %{type: "image", data: Base.encode64(File.read!(path)), mimeType: "image/png"}
  end

  defp text(text), do: ok([%{type: "text", text: text}])
  defp ok(content), do: %{content: content, isError: false}
  defp error(msg), do: %{content: [%{type: "text", text: msg}], isError: true}
end
