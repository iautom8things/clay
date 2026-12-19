defmodule ClayWeb.DeniedEntryTest do
  # shared: application config workspace is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui
  import Phoenix.LiveViewTest
  alias Clay.{History, Projects}

  setup :register_and_log_in_local_owner

  setup %{scope: scope} do
    tmp = Path.join(System.tmp_dir!(), "clay_denied_#{System.unique_integer([:positive])}")
    workspace = Application.fetch_env!(:clay, :workspace)
    Application.put_env(:clay, :workspace, tmp)

    on_exit(fn ->
      Application.put_env(:clay, :workspace, workspace)
      History.settle()
      File.rm_rf!(tmp)
    end)

    {:ok, project} = Projects.create(scope, "Hook holder")
    %{project: project}
  end

  @tag spec: "clay.drafting_rule.denials_in_chat"
  test "a refused tool call reads in the chat with its reason", %{conn: conn, project: project} do
    {:ok, view, _} = live(conn, ~p"/p/#{project.id}")

    entry =
      Clay.Chat.append(project, :denied,
        tool: "Write",
        reason: "main.scad is part of the main design, which is read-only while you build."
      )

    assert has_element?(view, "#denied-#{entry["id"]}", "Clay refused Write")
    assert has_element?(view, "#denied-#{entry["id"]}", "main.scad is part of the main design")
  end
end
