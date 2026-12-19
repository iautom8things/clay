defmodule ClayWeb.UI.ProgressTest do
  use ClayWeb.UICase, async: true
  @moduletag area: :ui

  test "a ring is determinate with a value and turns without one" do
    assigns = %{}

    html =
      rendered_to_string(~H"""
      <.ring value={1.4} label="Done" />
      <.ring label="Waiting" />
      """)

    assert attr_of(html, "[aria-label=Done]", "aria-valuenow") == "100"
    assert attr_of(html, "[aria-label=Done]", "style") == "--v: 1.0"
    assert attr_of(html, "[aria-label=Waiting]", "class") =~ "k-ring-spin"
    assert attr_of(html, "[aria-label=Waiting]", "aria-valuenow") == nil
  end

  test "bars and skeletons" do
    assigns = %{}

    html =
      rendered_to_string(~H"""
      <.bar value={0.5} label="Uploading" />
      <.skeleton lines={3} />
      """)

    assert attr_of(html, ".k-bar", "aria-valuenow") == "50"
    assert length(find(html, ".k-skel-line")) == 3
  end
end
