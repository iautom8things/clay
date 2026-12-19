defmodule ClayWeb.UI.SwitchTest do
  use ClayWeb.UICase, async: true
  @moduletag area: :ui

  test "a native switch checkbox after the hidden off value" do
    assigns = %{}

    html =
      rendered_to_string(
        ~H|<.switch name="mirror" value="1" unchecked_value="0" checked label="Mirror" />|
      )

    assert attr_of(html, "input[type=hidden]", "value") == "0"
    assert attr_of(html, "input[type=checkbox]", "role") == "switch"
    assert attr_of(html, "input[type=checkbox]", "switch") != nil
    assert attr_of(html, "input[type=checkbox]", "checked") != nil
    assert attr_of(html, "input[type=checkbox]", "aria-label") == "Mirror"
  end
end
