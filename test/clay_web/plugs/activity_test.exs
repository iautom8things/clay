defmodule ClayWeb.Plugs.ActivityTest do
  use ClayWeb.ConnCase, async: true
  @moduletag area: :runner
  @moduletag spec: "clay.local_service.update_waits"

  import Phoenix.LiveViewTest

  alias Clay.Proposals.{Proposal, Round}
  alias Clay.Repo
  alias ClayWeb.BrowserActivity
  alias ClayWeb.Plugs.Activity

  test "reasons name a recent browser and running rounds, and nothing when both are quiet" do
    assert Activity.reasons(nil, 0) == ""
    assert Activity.reasons(300, 0) == ""
    assert Activity.reasons(12, 0) == "Someone used Clay in a browser less than a minute ago.\n"

    assert Activity.reasons(150, 1) ==
             "Someone used Clay in a browser 2 min ago.\nA proposal round is running.\n"

    assert Activity.reasons(nil, 3) == "3 proposal rounds are running.\n"
  end

  test "GET /health/activity counts open rounds with a contender at work", %{conn: conn} do
    project =
      Repo.insert!(%Clay.Projects.Record{
        tenant_id: Clay.AccountsFixtures.user_fixture().tenant_id,
        slug: "activity-#{System.unique_integer([:positive])}",
        dir: "activity"
      })

    open = Repo.insert!(%Round{project_id: project.id, request: "A lid"})

    stopped =
      Repo.insert!(%Round{
        project_id: project.id,
        request: "A box",
        cancelled_at: DateTime.utc_now()
      })

    finished = Repo.insert!(%Proposal{round_id: open.id, backend: "claude", state: :done})
    Repo.insert!(%Proposal{round_id: stopped.id, backend: "codex", state: :running})

    quiet = activity(conn)
    assert response_content_type(quiet, :text)
    refute response(quiet, 200) =~ "proposal round"

    Repo.update!(Ecto.Changeset.change(finished, state: :running))
    assert response(activity(conn), 200) =~ "A proposal round is running.\n"
  end

  test "only a connected page counts as browser activity" do
    ref = :atomics.new(1, signed: true)
    event = [:phoenix, :live_view, :handle_event, :start]

    BrowserActivity.handle_event(event, %{}, %{socket: %Phoenix.LiveView.Socket{}}, ref)
    assert BrowserActivity.idle_seconds(ref) == nil

    connected = %Phoenix.LiveView.Socket{transport_pid: self()}
    BrowserActivity.handle_event(event, %{}, %{socket: connected}, ref)
    assert BrowserActivity.idle_seconds(ref) in 0..1
  end

  test "a page connecting records browser activity", %{conn: conn} do
    ref = :atomics.new(1, signed: true)
    id = {__MODULE__, make_ref()}
    :ok = BrowserActivity.attach(id, ref)
    on_exit(fn -> :telemetry.detach(id) end)

    {:ok, _view, _html} = live(conn, ~p"/users/log-in")
    assert is_integer(BrowserActivity.idle_seconds(ref))
  end

  # Through the endpoint itself, which mounts the plug before the router.
  defp activity(conn),
    do:
      ClayWeb.Endpoint.call(
        %{
          conn
          | method: "GET",
            request_path: "/health/activity",
            path_info: ["health", "activity"]
        },
        []
      )
end
