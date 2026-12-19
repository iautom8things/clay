defmodule Clay.Plugins.ChipsTest do
  use Clay.TestCase, async: true
  @moduletag area: :geometry

  alias Clay.Plugins.Run

  @texture %{
    "param_order" => ~w(pattern depth scale projection region edge_fade),
    "params" => %{
      "properties" => %{
        "pattern" => %{"type" => "string", "default" => "knurl"},
        "depth" => %{"type" => "number", "default" => 0.6, "x-unit" => "mm"},
        "scale" => %{"type" => "number", "default" => 0, "x-unit" => "mm"},
        "projection" => %{"type" => "string", "default" => "auto"},
        "region" => %{"type" => "object", "x-clay" => "region", "default" => %{}},
        "edge_fade" => %{"type" => "number", "default" => 1, "x-unit" => "mm"}
      }
    }
  }

  test "a card leads with what the plugin is about, then what changed, a region in words" do
    params = %{
      "pattern" => "hex",
      "depth" => 0.6,
      "scale" => 8,
      "projection" => "auto",
      "region" => %{
        "include" => [%{"side" => "top"}],
        "exclude" => [%{"box" => [[0, 0, 0], [1, 1, 1]]}]
      },
      "edge_fade" => 1
    }

    assert Run.chips(@texture, params, ~w(pattern depth scale region)) == [
             ["Pattern", "hex"],
             ["Depth", "0.6 mm"],
             ["Scale", "8 mm"],
             ["Region", "top except a box"]
           ]

    # A default the agent didn't give is noise on the card.
    assert Run.chips(@texture, params, ~w(pattern scale)) |> Enum.map(&hd/1) ==
             ["Pattern", "Scale", "Region"]
  end

  test "a list param is a count or its values, never JSON" do
    m = %{
      "param_order" => ~w(labels drawer styles),
      "params" => %{
        "properties" => %{
          "labels" => %{"type" => "array", "default" => []},
          "drawer" => %{"type" => "array", "default" => [], "x-unit" => "mm"},
          "styles" => %{"type" => "array", "default" => []}
        }
      }
    }

    params = %{
      "labels" => [%{"text" => "M3x6"}, %{"text" => "M3x8"}],
      "drawer" => [412, 297],
      "styles" => ["pred", "plain"]
    }

    assert Run.chips(m, params) == [
             ["Labels", "2"],
             ["Drawer", "412 x 297 mm"],
             ["Styles", "pred, plain"]
           ]
  end
end
