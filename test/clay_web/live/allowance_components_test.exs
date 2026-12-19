defmodule ClayWeb.AllowanceComponentsTest do
  use Clay.TestCase, async: true
  @moduletag area: :ui

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias ClayWeb.AllowanceComponents

  defp pause(pause) do
    html = render_component(&AllowanceComponents.pause/1, pause: pause)
    html |> LazyHTML.from_fragment() |> LazyHTML.text() |> String.split() |> Enum.join(" ")
  end

  test "a hosted pause points at the session's checkpoint and names the limit it reached" do
    text = pause(%{"reason" => "wall_time", "hosted" => true, "revision" => nil})
    assert text =~ "Your files are saved as of the design session's last checkpoint."
    assert text =~ "This turn reached 30 minutes."
    assert text =~ "Continue from here"
    refute text =~ "couldn't save"

    text = pause(%{"reason" => "session_lease", "hosted" => true, "revision" => nil})
    assert text =~ "This turn reached the end of its design session's time."
    refute text =~ "30 minutes"
  end

  test "a local pause without a revision asks to save first" do
    text = pause(%{"reason" => "wall_time", "revision" => nil})
    assert text =~ "We couldn't save a revision."
    assert text =~ "Save and continue"
  end
end
