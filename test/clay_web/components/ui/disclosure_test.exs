defmodule ClayWeb.UI.DisclosureTest do
  use ClayWeb.UICase, async: true
  @moduletag area: :ui

  test "a details element whose open state the server never resets" do
    assigns = %{}

    html =
      rendered_to_string(~H|<.disclosure id="rot" title="Rotation" open>Fields</.disclosure>|)

    assert attr_of(html, "details#rot", "open") != nil
    assert attr_of(html, "details#rot", "phx-mounted") =~ "ignore_attrs"
    assert [_] = find(html, "summary.k-row .k-disclosure-chev")
  end
end
