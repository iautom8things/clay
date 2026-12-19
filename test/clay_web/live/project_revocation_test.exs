defmodule ClayWeb.ProjectRevocationTest do
  # shared: application config workspace is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui
  import Phoenix.LiveViewTest
  require Phoenix.LiveView
  alias Clay.{Chat, Project, Projects, Repo}
  alias Clay.Accounts.Scope
  alias Clay.Projects.Record

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp, conn: conn} do
    previous = Application.fetch_env!(:clay, :workspace)
    Application.put_env(:clay, :workspace, tmp)
    on_exit(fn -> Application.put_env(:clay, :workspace, previous) end)
    user = Clay.AccountsFixtures.user_fixture()
    {:ok, project} = Projects.create(Scope.for_user(user), "Revocation")
    File.mkdir_p!(Project.path(project, "out"))

    File.write!(
      Project.path(project, "out/scene.json"),
      Jason.encode!(%{version: 1, objects: []})
    )

    %{conn: log_in_user(conn, user), project: project, user: user}
  end

  test "the owner receives private chat and opens plugin history through a URL patch", context do
    %{conn: conn, project: project} = context
    {:ok, view, _} = live(conn, "/p/#{project.id}")
    :erlang.trace(view.pid, true, [:send, {:tracer, self()}])
    {:ok, entry} = Chat.append_private(project, text: "Owner's message")
    assert has_element?(view, "#chat-#{entry["id"]}", "Owner's message")
    assert Enum.any?(outgoing_diffs(view.pid), &String.contains?(inspect(&1), entry["id"]))
    render_patch(view, "/p/#{project.id}?sheet=plugins")
    assert has_element?(view, "#plugins-sheet[data-show=true]")
  end

  test "a revoked view disconnects without sending the new owner's private chat", context do
    %{conn: conn, project: project} = context
    {:ok, view, _} = live(conn, "/p/#{project.id}")
    render_async(view, to_timeout(second: 30))
    new_project = move_owner(project)
    monitor = Process.monitor(view.pid)
    :erlang.trace(view.pid, true, [:call, :send, :receive, {:tracer, self()}])
    {:ok, entry} = Chat.append_private(new_project, text: "New owner's private message")
    pid = view.pid
    assert_receive {:trace, ^pid, :receive, {:chat, ^entry}}, 1000
    assert_redirect(view, "/", 1000)
    assert_receive {:DOWN, ^monitor, :process, ^pid, _reason}, 1000
    refute Enum.any?(outgoing_diffs(pid), &String.contains?(inspect(&1), entry["id"]))
  end

  test "a revoked view denies URL patches before opening plugin history", context do
    %{conn: conn, project: project} = context
    {:ok, view, _} = live(conn, "/p/#{project.id}")
    # The mount's async work lands before the owner changes, or its hook denies first.
    render_async(view)
    move_owner(project)
    :erlang.trace(view.pid, true, [:call, {:tracer, self()}])

    assert {:error, {:redirect, %{to: "/"}}} =
             render_patch(view, "/p/#{project.id}?sheet=plugins")
  end

  test "a revoked view denies project reload notifications", context do
    %{conn: conn, project: project} = context
    {:ok, view, _} = live(conn, "/p/#{project.id}")
    # The mount's async work lands before the owner changes, or its hook denies first.
    render_async(view)
    move_owner(project)
    :erlang.trace(view.pid, true, [:call, {:tracer, self()}])
    Chat.broadcast(project.id, {:project, :changed})
    assert_redirect(view, "/", 1000)
  end

  test "the owner receives an outstanding plugin task result", %{conn: conn, project: project} do
    {:ok, view, _} = live(conn, "/p/#{project.id}")
    task = waiting_result(view, {:plugin, "Applied"}, {:error, "Plugin result"})
    send(task, :finish)
    render_async(view, to_timeout(second: 30))
    assert has_element?(view, "#flash-error", "Plugin result")
  end

  test "a revoked view denies outstanding plugin task results", context do
    %{conn: conn, project: project} = context
    {:ok, view, _} = live(conn, "/p/#{project.id}")
    render_async(view, to_timeout(second: 30))
    key = {:plugin, "Applied"}
    private_result = "New owner's private plugin result"
    task = waiting_result(view, key, {:error, private_result})
    move_owner(project)
    pid = view.pid
    monitor = Process.monitor(pid)
    :erlang.trace(pid, true, [:call, :send, :receive, {:tracer, self()}])
    send(task, :finish)

    assert_receive {:trace, ^pid, :receive,
                    {:phoenix, :async_result,
                     {:start, {_ref, nil, ^key, {:ok, {:error, ^private_result}}}}}},
                   1000

    assert_redirect(view, "/", 1000)
    assert_receive {:DOWN, ^monitor, :process, ^pid, _reason}, 1000
    refute Enum.any?(outgoing_diffs(pid), &String.contains?(inspect(&1), private_result))
  end

  defp waiting_result(view, key, result) do
    recipient = self()
    supervisor = start_supervised!(Task.Supervisor)

    # Control task completion while retaining the real LiveView result callback.
    :sys.replace_state(view.pid, fn state ->
      socket =
        Phoenix.LiveView.start_async(
          state.socket,
          key,
          fn ->
            send(recipient, {:async_waiting, self()})

            receive do
              :finish -> result
            end
          end,
          supervisor: supervisor
        )

      %{state | socket: socket}
    end)

    assert_receive {:async_waiting, task}, 1000
    on_exit(fn -> send(task, :finish) end)
    task
  end

  defp move_owner(project) do
    other = Clay.AccountsFixtures.user_fixture()

    Repo.get!(Record, project.id)
    |> Ecto.Changeset.change(tenant_id: other.tenant_id)
    |> Repo.update!()

    Projects.get!(project.id)
  end

  defp outgoing_diffs(pid) do
    ref = :erlang.trace_delivered(:all)
    assert_receive {:trace_delivered, :all, ^ref}, 1000
    collect_diffs(pid)
  end

  defp collect_diffs(pid) do
    receive do
      {:trace, ^pid, :send, %Phoenix.Socket.Message{event: "diff", payload: diff}, _recipient} ->
        [diff | collect_diffs(pid)]
    after
      0 -> []
    end
  end
end
