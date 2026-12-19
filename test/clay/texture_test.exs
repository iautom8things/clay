defmodule Clay.TextureTest do
  # The Texture panel is texture plugin params in plain terms: whatever it shows must
  # come back as the params a run was given, and what it applies must be params the
  # plugin takes.
  use Clay.TestCase, async: true
  @moduletag area: :geometry

  alias Clay.Plugins.{Manifest, Schema}
  alias Clay.Texture

  @plugin Path.expand("../../plugins/texture", __DIR__)

  setup_all do
    {:ok, m} = Manifest.load(@plugin)
    %{schema: m["params"], m: m}
  end

  test "the panel's defaults are the plugin's", %{schema: schema} do
    {:ok, plugin} = Schema.cast(schema, %{})
    params = Texture.params(Texture.defaults())

    for key <- Map.keys(params) -- ["scale"],
        do: assert(params[key] == plugin[key], "#{key}: #{inspect(params[key])}")

    assert params["scale"] == 0
  end

  test "every state the panel can reach casts as plugin params", %{schema: schema} do
    state =
      Texture.defaults()
      |> Texture.pick("hex")
      |> Texture.put("scale", "9.5")
      |> Texture.put("depth", "1.2")
      |> Texture.put("direction", "both")
      |> Texture.put("rotation", "-45")
      |> Texture.put("offset_v", "2.5")
      |> Texture.put("invert", "true")
      |> Texture.put("smoothing", "0.4")
      |> Texture.put("edge_fade", "2")
      |> Texture.put("projection", "cylinder")
      |> Texture.put("axis", "x")
      |> Texture.put("resolution", "0.3")
      |> Texture.put("max_triangles", "500000")
      |> Texture.put("outside_only", "false")
      |> Texture.put("keep_clear", "false")
      |> Texture.put("projection", "wrap")
      |> Texture.put("top", "45")
      |> Texture.put("bottom", "0")
      |> Map.put(:selection, "sel_1")
      |> Texture.put("paint", "exclude")

    params = Texture.params(state)
    assert {:ok, _} = Schema.cast(schema, params)

    assert %{
             "scale" => 9.5,
             "offset" => [0, 2.5],
             "direction" => "both",
             "invert" => true,
             "keep_clear" => false,
             "projection" => "wrap"
           } = params

    assert params["region"] == %{
             "exclude" => [%{"selection" => "sel_1"}, %{"side" => "top", "within_deg" => 45}]
           }
  end

  test "a run's params open the panel as they were, the agent's own rules kept" do
    region = %{
      "include" => [%{"selection" => "sel_9"}, %{"inside" => "grip_zone"}],
      "exclude" => [%{"side" => "bottom"}, %{"side" => "top", "within_deg" => 10}]
    }

    given = %{"pattern" => "wood", "depth" => 0.4, "scale" => 0, "region" => region}
    state = Texture.from_params(given, Texture.defaults(), ".clay/media/photo.jpg")

    assert %{pattern: "wood", depth: 0.4, scale: nil, top: 10, bottom: 30} = state
    assert %{keep_clear: false} = Texture.from_params(%{"keep_clear" => false})
    assert %{paint: "include", selection: "sel_9", image: ".clay/media/photo.jpg"} = state
    assert state.extra == %{"include" => [%{"inside" => "grip_zone"}], "exclude" => []}

    # painting "only here" stands in for the agent's includes; its excludes stay
    assert Texture.region(state) == %{
             "include" => [%{"selection" => "sel_9"}],
             "exclude" => [%{"side" => "top", "within_deg" => 10}, %{"side" => "bottom"}]
           }

    assert %{"include" => [%{"inside" => "grip_zone"}], "exclude" => excludes} =
             Texture.region(Texture.put(state, "paint", "exclude"))

    assert %{"selection" => "sel_9"} in excludes
  end

  test "sides only reads as masks that pick the same faces" do
    state = Texture.from_params(%{"region" => %{"include" => [%{"side" => "sides"}]}})
    assert %{top: 60, bottom: 60} = state
    assert Texture.region(state)["exclude"] |> Enum.map(& &1["within_deg"]) == [60, 60]
    assert Texture.region(Texture.put(state, "skip_ends", "false")) == %{}
    assert %{top: 60, bottom: 60} = Texture.put(state, "skip_ends", "true")
  end

  test "apply is a fresh run, or a rerun on a part the texture plugin made" do
    state = Texture.defaults() |> Texture.pick("hex")
    catalog = [%{id: "hex", tile_mm: 6}]

    assert %{"plugin" => "texture", "inputs" => %{"object" => "lid"}, "params" => p} =
             Texture.to_args(state, "lid", false, catalog)

    assert p["scale"] == 6

    assert %{"rerun" => "lid", "params" => %{"pattern" => "hex"}} =
             args = Texture.to_args(state, "lid", true, catalog)

    refute Map.has_key?(args, "inputs")

    photo = %{Texture.pick(state, "image") | image: ".clay/media/p.jpg"}

    assert %{"rerun" => "lid", "inputs" => %{"image" => ".clay/media/p.jpg"}} =
             Texture.to_args(photo, "lid", true, catalog)

    assert Texture.scale(photo, catalog) == 30
  end

  test "fields that don't parse leave the state alone" do
    s = Texture.defaults()
    assert Texture.put(s, "depth", "lots") == s
    assert Texture.put(s, "direction", "sideways") == s
    assert Texture.put(s, "scale", "0") == s
    assert Texture.put(s, "nonsense", "1") == s
    assert Texture.put(s, "max_triangles", "99").max_triangles == 10_000
  end

  test "the catalog lists every shipped texture by category, in the plugin's enum", %{m: m} do
    enum = get_in(m, ["params", "properties", "pattern", "enum"])
    catalog = Texture.catalog(@plugin)
    assert length(catalog) >= 40
    assert Enum.map(catalog, & &1.id) -- enum == []
    assert MapSet.new(catalog, & &1.category) == MapSet.new(Texture.categories())

    for t <- catalog do
      assert File.regular?(Path.join(@plugin, "textures/thumbs/#{t.id}.png")), t.id
      assert File.regular?(Path.join(@plugin, "textures/preview/#{t.id}.png")), t.id
    end
  end
end
