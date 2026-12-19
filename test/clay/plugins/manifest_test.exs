defmodule Clay.Plugins.ManifestTest do
  use Clay.TestCase, async: true
  @moduletag area: :geometry

  alias Clay.Plugins.{Manifest, Schema, Search}

  @repo_plugins Path.expand("../../../plugins", __DIR__)

  # This guards the plugin builders' work: a manifest that doesn't validate
  # never reaches the agent, so it fails here first.
  test "every plugin in plugins/ validates" do
    for manifest <- Path.wildcard(Path.join(@repo_plugins, "*/manifest.json")) do
      dir = Path.dirname(manifest)

      case Manifest.load(dir) do
        {:ok, m} ->
          assert m["id"] == Path.basename(dir)

        {:error, errors} ->
          flunk("plugins/#{Path.basename(dir)} is broken:\n" <> Enum.join(errors, "\n"))
      end
    end
  end

  @tag :cut_context
  @tag spec: "clay.cut_connectors.choices"
  test "cut defaults remain glue and preserve every legacy plane connector selection" do
    for plugin <- ~w(curve_split split) do
      assert {:ok, m} = Manifest.load(Path.join(@repo_plugins, plugin))
      assert {:ok, defaults} = Schema.cast(m["params"], %{}, "params", Clay.Settings.printers())
      assert defaults["joint"] == "glue"
      assert m["params"]["properties"]["joint"]["enum"] == ~w(glue press snap none)
    end

    assert {:ok, m} = Manifest.load(Path.join(@repo_plugins, "split"))

    for connector <- ~w(dowel pin dovetail puzzle none) do
      assert {:ok, params} =
               Schema.cast(
                 m["params"],
                 %{"connector" => connector},
                 "params",
                 Clay.Settings.printers()
               )

      assert params["joint"] == "glue"
      assert params["connector"] == connector
    end

    assert {:ok, params} =
             Schema.cast(
               m["params"],
               %{"joint" => "none", "connector" => "none"},
               "params",
               Clay.Settings.printers()
             )

    assert params["joint"] == params["connector"]
  end

  @tag spec: ["clay.plugins.manifest_diagnostics"]
  test "a broken manifest reports every problem at once" do
    dir = Path.expand("../../support/plugins/broken_manifest", __DIR__)
    assert {:error, errors} = Manifest.load(dir)

    for expected <- [
          "unknown fields: colour",
          "version must be semver, such as 1.0.0",
          "api_version must be 1",
          "title must be 1 to 4 words",
          "keywords must be 3 to 30 words or short phrases",
          "runtime.entry missing.py doesn't exist",
          "params.depth needs a description",
          "params.depth needs a default (or list it in required)",
          "examples must list at least 2"
        ],
        do: assert(expected in errors, "missing: #{expected}\nin: #{inspect(errors)}")
  end

  @tag spec: ["clay.plugins.manifest_diagnostics"]
  test "an example that doesn't fit the params fails the manifest" do
    dir = Path.join(System.tmp_dir!(), "clay-manifest-#{System.unique_integer([:positive])}/ex")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(Path.dirname(dir)) end)
    File.write!(Path.join(dir, "main.py"), "")
    File.write!(Path.join(dir, "guide.md"), "")

    good =
      Jason.decode!(File.read!(Path.expand("../../support/plugins/grow/manifest.json", __DIR__)))

    bad =
      good
      |> Map.put("id", "ex")
      |> put_in(["examples", Access.at(0), "params"], %{"factor" => 9, "colour" => "red"})
      |> put_in(["examples", Access.at(1), "inputs"], %{})

    File.write!(Path.join(dir, "manifest.json"), Jason.encode!(bad))
    assert {:error, errors} = Manifest.load(dir)

    assert errors == [
             "examples[0].params.colour isn't a param (factor, paint, region)",
             "examples[0].params.factor: 9 is above the maximum 2 (%)",
             "examples[1].inputs.object is required"
           ]
  end

  test "neighbours is true or false, on an object slot" do
    dir = Path.join(System.tmp_dir!(), "clay-manifest-#{System.unique_integer([:positive])}/ex")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(Path.dirname(dir)) end)
    File.write!(Path.join(dir, "main.py"), "")
    File.write!(Path.join(dir, "guide.md"), "")

    good =
      Jason.decode!(File.read!(Path.expand("../../support/plugins/grow/manifest.json", __DIR__)))
      |> Map.put("id", "ex")

    for {type, neighbours} <- [{"object", "yes"}, {"objects", true}] do
      bad =
        good
        |> put_in(["inputs", Access.at(0), "type"], type)
        |> put_in(["inputs", Access.at(0), "neighbours"], neighbours)

      File.write!(Path.join(dir, "manifest.json"), Jason.encode!(bad))
      assert {:error, errors} = Manifest.load(dir)
      assert Enum.any?(errors, &(&1 =~ "neighbours must be true or false, on an object slot"))
    end
  end

  describe "params" do
    @schema %{
      "type" => "object",
      "properties" => %{
        "depth" => %{
          "type" => "number",
          "x-unit" => "mm",
          "minimum" => 0.2,
          "maximum" => 3,
          "default" => 0.6,
          "description" => "d"
        },
        "count" => %{"type" => "integer", "default" => 2, "description" => "n"},
        "pattern" => %{
          "type" => "string",
          "enum" => ["knurl", "hex"],
          "default" => "knurl",
          "description" => "p"
        },
        "color" => %{
          "type" => "string",
          "x-clay" => "color",
          "default" => "#ffffff",
          "description" => "c"
        },
        "region" => %{
          "type" => "object",
          "x-clay" => "region",
          "default" => %{},
          "description" => "r"
        },
        "sizes" => %{
          "type" => "array",
          "items" => %{"type" => "number"},
          "maxItems" => 2,
          "default" => [],
          "description" => "s"
        },
        "target" => %{"type" => "string", "description" => "t"}
      },
      "required" => ["target"]
    }

    test "fill defaults and coerce numeric strings, as Codex sends them" do
      assert {:ok, params} =
               Schema.cast(@schema, %{"depth" => "1.5", "count" => "3", "target" => "lid"})

      assert params["depth"] == 1.5
      assert params["count"] == 3
      assert params["pattern"] == "knurl"
      assert params["sizes"] == []
    end

    test "report every problem at once" do
      assert {:error, errors} =
               Schema.cast(@schema, %{
                 "depth" => 12,
                 "count" => "x",
                 "pattern" => "zig",
                 "color" => "red",
                 "region" => %{"include" => [%{"side" => "up"}]},
                 "sizes" => [1, 2, 3],
                 "colour" => 1
               })

      assert errors == [
               "params.colour isn't a param (color, count, depth, pattern, region, sizes, target)",
               ~s(params.color: "red" isn't a #rrggbb colour),
               ~s(params.count: "x" isn't a whole number),
               "params.depth: 12 is above the maximum 3 (mm)",
               ~s(params.pattern: "zig" isn't one of knurl, hex),
               "params.region.include[0].side must be one of top, bottom, front, back, left, right, sides",
               "params.sizes takes at most 2 items, it has 3",
               "params.target is required"
             ]
    end

    test "a schema outside the subset is refused" do
      bad = %{
        "type" => "object",
        "properties" => %{
          "x" => %{"type" => "float", "oneOf" => [], "description" => "x", "default" => 1}
        }
      }

      assert Schema.errors(bad) == [
               "params.x uses oneOf, which Clay's schema subset doesn't know",
               "params.x.type must be one of number, integer, string, boolean, array, object"
             ]
    end
  end

  test "search ranks texture first for \"knurl the grip\"" do
    manifests = [
      %{
        "id" => "texture",
        "title" => "Surface texture",
        "kind" => "transform",
        "category" => "surface",
        "summary" =>
          "Displaces a part's surface with a grip or decorative texture (knurl, diamond, hex, carbon, leather, wood, brick, voronoi or a photo) and keeps it watertight.",
        "keywords" => [
          "texture",
          "knurl",
          "knurled",
          "grip",
          "bumpy",
          "pattern",
          "leather",
          "wood grain",
          "hex",
          "carbon"
        ],
        "examples" => [%{"say" => "texture the grip with 0.6 mm knurl, skip the bottom"}]
      },
      %{
        "id" => "bosl2",
        "title" => "BOSL2",
        "kind" => "library",
        "category" => "library",
        "summary" => "BOSL2 for your .scad: threads, hinges, snap joiners and knurled cylinders.",
        "keywords" => ["bosl2", "thread", "hinge", "snap", "knurled cylinder", "gear"],
        "examples" => [%{"say" => "knurl the cap"}]
      },
      %{
        "id" => "split",
        "title" => "Split to fit",
        "kind" => "split",
        "category" => "fit",
        "summary" =>
          "Cuts a part into pieces that fit the printer's bed, joined with dowels or dovetails.",
        "keywords" => ["split", "cut", "too big", "bed", "a1 mini", "dowel"],
        "examples" => [%{"say" => "split this so it fits the A1 mini"}]
      }
    ]

    index = Search.index(manifests)

    assert [{%{"id" => "texture"}, _}, {%{"id" => "bosl2"}, _}] =
             Search.search(index, "knurl the grip")

    assert [{%{"id" => "split"}, _} | _] =
             Search.search(index, "split this so it fits the A1 mini")

    assert Search.search(index, "the a an") == []
    assert [{%{"id" => "bosl2"}, _}] = Search.search(index, "knurl", "library")
  end
end
