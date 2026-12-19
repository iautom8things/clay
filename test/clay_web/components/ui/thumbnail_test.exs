defmodule ClayWeb.UI.ThumbnailTest do
  use ClayWeb.UICase, async: true
  @moduletag area: :ui

  test "a lazy picture on the studio backdrop, with a determinate ring while uploading" do
    assigns = %{}

    html =
      rendered_to_string(
        ~H|<.thumbnail src="/t.png" alt="Trophy" aspect="16:10" progress={0.4} />|
      )

    assert attr_of(html, ".k-thumb", "data-aspect") == "16:10"
    assert attr_of(html, "img", "loading") == "lazy"
    assert attr_of(html, "[role=progressbar]", "aria-valuenow") == "40"
  end
end
