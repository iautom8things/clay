defmodule Clay.Export.SeamsTest do
  use Clay.TestCase, async: true
  @moduletag area: :print

  alias Clay.Export.Seams
  alias Clay.Scene.Object

  test "printability flags the absent plan and distinguishes bed back from assembly back" do
    part = %Object{id: "ball", role: "part"}
    assert Seams.text(part) =~ "no seam plan"

    part = %{
      part
      | print: %{"extras" => %{"print_extras" => %{"settings" => %{"seam_position" => "back"}}}}
    }

    assert Seams.text(part) =~ "bed +Y after print rotation and plate packing"
    assert Seams.text(part) =~ "No viewing-angle reason recorded"
  end

  test "a chosen line accompanies the geometric verdict without claiming measured starts" do
    part = %Object{
      id: "ball",
      print: %{
        "extras" => %{
          "print_extras" => %{
            "seam" => %{
              "position" => "aligned",
              "note" => "Rearward meridian away from the plaque."
            }
          }
        }
      }
    }

    result = Seams.annotate(%{"summary" => "Prints without support.", "issues" => []}, part)
    assert result["issues"] == []
    assert result["summary"] =~ "Prints without support."
    assert result["summary"] =~ "Rearward meridian away from the plaque"
    assert result["seam"] =~ "not measured G-code or a physical print"
  end

  test "moving seam modes warn about visible starts" do
    for {mode, warning} <- [{"random", "scatters"}, {"nearest", "between layers"}] do
      part = %Object{
        id: "ball",
        print: %{"extras" => %{"print_extras" => %{"settings" => %{"seam_position" => mode}}}}
      }

      assert Seams.text(part) =~ warning
    end
  end

  test "malformed saved or unavailable-plugin data never crashes printability" do
    for seam <- [
          "invalid",
          [],
          123,
          %{"position" => "aligned", "note" => %{"untrusted" => "value"}},
          %{"position" => %{}, "note" => "Rear line."},
          %{"position" => "rear", "note" => "Rear line."},
          %{"position" => "aligned"},
          %{"position" => "aligned", "note" => " "}
        ] do
      part = %Object{id: "ball", print: %{"extras" => %{"print_extras" => %{"seam" => seam}}}}
      assert Seams.text(part) =~ "invalid seam plan"
      result = Seams.annotate(%{"summary" => "Geometry checked.", "issues" => []}, part)
      assert result["issues"] == []
      assert result["summary"] =~ "Geometry checked."
      assert result["seam"] =~ "record its viewing-angle reason again"
    end

    for print <- [nil, %{}, %{"extras" => []}, %{"extras" => %{"print_extras" => "invalid"}}] do
      assert Seams.text(%Object{id: "ball", print: print}) =~ "no seam plan"
    end
  end
end
