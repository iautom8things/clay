defmodule ClayWeb.Project.Live.SharedTest do
  use Clay.TestCase, async: true
  @moduletag area: :ui

  alias ClayWeb.Project.Live.Shared

  @tag spec: "clay.studio_shell.toasts"
  test "a toast replaces an info flash and leaves an error standing" do
    socket = %Phoenix.LiveView.Socket{
      assigns: %{
        __changed__: %{},
        flash: %{"info" => "Comparison ended.", "error" => "Collides with Main"}
      }
    }

    socket = Shared.show_toast(socket, "Picked B", 7)
    assert socket.assigns.flash == %{"error" => "Collides with Main"}
    assert %{text: "Picked B", undo: 7} = socket.assigns.toast
  end
end
