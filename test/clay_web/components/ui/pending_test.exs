defmodule ClayWeb.UI.PendingTest do
  use ClayWeb.UICase, async: true
  @moduletag area: :ui

  alias ClayWeb.UI.{Button, Chip, Menu, Segmented, Sheet, Toast, Toolbar}

  alias ClayWeb.UI.List, as: UIList

  defp content, do: [%{inner_block: fn _, _ -> "Work" end}]
  defp click(id), do: %{id: id, "phx-click": "work"}
  defp items, do: [%{id: "pending-menu-item", label: "Work", "phx-click": "work"}]

  @tag spec: "clay.ui_feedback.pending_controls"
  test "every clickable library component renders a pending style" do
    html =
      [
        render_component(&Button.button/1, rest: click("pending-button"), inner_block: content()),
        render_component(&Button.icon_button/1,
          rest: click("pending-icon"),
          icon: "hero-plus",
          label: "Work"
        ),
        render_component(&UIList.list_row/1,
          id: "pending-row",
          rest: click("pending-row"),
          title: "Work"
        ),
        render_component(&Chip.chip/1,
          id: "pending-chip",
          rest: click("pending-chip"),
          inner_block: content()
        ),
        render_component(&Chip.chip/1,
          id: "pending-attachment",
          variant: "attachment",
          on_remove: "work",
          inner_block: content()
        ),
        render_component(&Segmented.segmented/1,
          id: "pending-tabs",
          tabs: true,
          label: "Pending tabs",
          event: "work",
          options: [%{id: "pending-tab", value: "one", label: "One"}]
        ),
        render_component(&Toolbar.tool_button/1,
          id: "pending-tool",
          rest: click("pending-tool"),
          icon: "hero-plus",
          label: "Work"
        ),
        render_component(&Menu.menu/1, id: "pending-menu", item: items()),
        render_component(&Sheet.sheet/1, id: "pending-sheet", title: "Work"),
        render_component(&Toast.toast/1,
          id: "pending-toast",
          on_close: "work",
          inner_block: content()
        ),
        render_component(&Menu.action_sheet/1,
          id: "pending-confirm",
          title: "Work?",
          confirm_label: "Work",
          on_confirm: "work"
        )
      ]
      |> IO.iodata_to_binary()

    css = File.read!("assets/css/ui.css")

    selectors =
      Regex.scan(~r/\.phx-click-loading:is\([^)]+\)|\.k-btn\.phx-click-loading/, css)
      |> List.flatten()
      |> Enum.map(&String.replace(&1, ".phx-click-loading", ""))
      |> Enum.uniq()
      |> Enum.join(", ")

    assert length(find(html, "[phx-click]")) >= 11
    assert find(html, "[phx-click]:not(:is(#{selectors}))") == []
    assert [_] = find(html, "#pending-icon .k-btn-spin[aria-hidden=true]")

    assert [["push", %{"loading" => "#pending-menu-trigger"}]] =
             attr_of(html, "#pending-menu-item", "phx-click") |> Jason.decode!()
  end

  @tag spec: "clay.ui_feedback.pending_controls"
  test "async controls keep their pending state until their caller clears loading" do
    html =
      [
        render_component(&Button.button/1,
          rest: click("busy-button"),
          loading: true,
          inner_block: content()
        ),
        render_component(&Button.icon_button/1,
          rest: click("busy-icon"),
          loading: true,
          icon: "hero-plus",
          label: "Work"
        ),
        render_component(&UIList.list_row/1,
          id: "busy-row",
          rest: click("busy-row"),
          loading: true,
          title: "Work"
        ),
        render_component(&Chip.chip/1,
          id: "busy-chip",
          rest: click("busy-chip"),
          loading: true,
          inner_block: content()
        ),
        render_component(&Menu.menu/1, id: "busy-menu", loading: true, item: items())
      ]
      |> IO.iodata_to_binary()

    for id <- ~w(busy-button busy-icon busy-row busy-chip busy-menu-trigger) do
      assert [_] = find(html, "##{id}[data-loading][aria-busy=true]")
    end
  end
end
