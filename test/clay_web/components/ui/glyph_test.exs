defmodule ClayWeb.UI.GlyphTest do
  use ClayWeb.UICase, async: true
  @moduletag area: :ui

  test "Kiln glyphs are inline SVG, Heroicons are classes; both are decorative unless labelled" do
    assigns = %{}

    html =
      rendered_to_string(~H"""
      <.glyph name="k-section" class="size-5" />
      <.glyph name="hero-printer" label="Print" />
      """)

    assert attr_of(html, "svg.k-glyph", "aria-hidden") == "true"
    assert length(find(html, "svg.k-glyph path")) == 3
    assert attr_of(html, "svg path[stroke-dasharray]", "stroke-dasharray") == "1.5 2.5"
    assert attr_of(html, "span.hero-printer", "role") == "img"
  end

  test "k-bucket is Colors' paint bucket: a body, the paint line and handle, a drop" do
    assigns = %{}
    html = rendered_to_string(~H|<.glyph name="k-bucket" label="Colors" />|)

    assert "k-bucket" in ClayWeb.UI.Glyph.kiln_names()
    assert attr_of(html, "svg.k-glyph", "aria-label") == "Colors"
    assert length(find(html, "svg path")) == 3
  end

  test "every Kiln glyph renders" do
    for name <- ClayWeb.UI.Glyph.kiln_names() do
      assigns = %{name: name}
      assert [_ | _] = find(rendered_to_string(~H|<.glyph name={@name} />|), "svg path")
    end
  end

  @tag spec: "clay.studio_shell.direct_cad"
  test "direct CAD glyphs k-add, k-scale, k-carve, k-zone, k-supports, k-no-supports, k-drop-bed, k-center-bed, k-mirror, k-flatten, and k-dims render" do
    for name <-
          ~w(k-add k-scale k-carve k-zone k-supports k-no-supports k-drop-bed k-center-bed k-mirror k-flatten k-dims) do
      assert name in ClayWeb.UI.Glyph.kiln_names()
      assigns = %{name: name}
      assert [_ | _] = find(rendered_to_string(~H|<.glyph name={@name} />|), "svg path")
    end
  end
end
