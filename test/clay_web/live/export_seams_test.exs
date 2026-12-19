defmodule ClayWeb.ExportSeamsTest do
  use ClayWeb.ConnCase, async: true
  @moduletag area: :ui

  import Phoenix.LiveViewTest

  test "the Print sheet shows the expected seam line and why it is hidden" do
    project = %Clay.Project{slug: "zt_seams", dir: "/tmp/zt_seams", title: "Seams"}

    report = %{
      "plates" => [],
      "filaments" => [],
      "issues" => [],
      "seams" => [
        %{
          "object" => "ball",
          "name" => "Football",
          "position" => "aligned",
          "note" => "Rearward meridian away from the plaque. Lace contours have separate starts."
        }
      ]
    }

    document =
      render_component(ClayWeb.ExportComponents,
        id: "export-seam-test",
        project: project,
        current_scope: nil,
        jobs: [],
        report: report
      )
      |> LazyHTML.from_fragment()

    row = LazyHTML.query(document, "#print-seams #print-seam-ball")
    assert LazyHTML.text(row) =~ "Football"
    assert LazyHTML.text(row) =~ "Expected aligned seams"
    assert LazyHTML.text(row) =~ "away from the plaque"
    assert LazyHTML.text(row) =~ "Lace contours have separate starts"
  end
end
