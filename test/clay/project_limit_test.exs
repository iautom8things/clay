defmodule Clay.ProjectLimitTest do
  # Hosted, an account makes at most its plan's `project_limit` projects,
  # since each one's folder stays on control's disk. Clay Local has none.
  # shared: application config hosted, project_limits, workspace is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :runner

  import Clay.Test.Hosted, only: [put_env: 2]
  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest

  alias Clay.{Projects, Repo, Usage}
  alias Clay.Accounts.Scope
  alias Clay.Projects.Record

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    put_env(:workspace, tmp)
    put_env(:hosted, true)
    put_env(:project_limits, %{free: 3, trial: 1, credits: 2, pro: 10})
    :ok
  end

  defp account(plan) do
    user = Clay.AccountsFixtures.user_fixture()
    scope = Scope.for_user(user)
    now = DateTime.utc_now()

    {:ok, account} =
      Usage.configure_account(
        scope.tenant_id,
        plan,
        DateTime.add(now, -60),
        DateTime.shift(now, month: 1)
      )

    # Credits to spend, so the make bar is open.
    if plan == :credits,
      do: {:ok, _} = Usage.top_up(scope.tenant_id, :starter, "limit-test", account.period_start)

    %{user: user, scope: scope}
  end

  defp folders(tmp), do: tmp |> File.ls!() |> Enum.sort()

  defp rows(scope),
    do: Repo.aggregate(from(p in Record, where: p.tenant_id == ^scope.tenant_id), :count)

  test "a credits account makes its plan's projects, then is told to open one of its own",
       %{tmp_dir: tmp} do
    %{scope: scope} = account(:credits)
    assert {:ok, hook} = Projects.create(scope, "Hook")
    assert {:ok, shelf} = Projects.create(scope, "Shelf")

    assert {:error, "2-project limit: open one of yours"} =
             Projects.create(scope, "Bin")

    assert rows(scope) == 2
    assert folders(tmp) == Enum.sort([hook.id, shelf.id])
  end

  test "a trial makes one project", %{tmp_dir: tmp} do
    %{scope: scope} = account(:trial)
    assert {:ok, hook} = Projects.create(scope, "Hook")

    assert {:error, "Trial covers one project: buy credits"} =
             Projects.create(scope, "Shelf")

    assert rows(scope) == 1
    assert folders(tmp) == [hook.id]
  end

  test "a slot refused for another reason than the limit says Clay couldn't, and logs it",
       %{tmp_dir: tmp} do
    # No usage account, so the claim fails as account_not_found.
    scope = Scope.for_user(Clay.AccountsFixtures.user_fixture())

    log =
      capture_log(fn ->
        assert {:error, "Clay couldn't make a project just now"} = Projects.create(scope, "Hook")
      end)

    assert log =~ "event: :project_create_failed"
    assert log =~ scope.tenant_id
    assert rows(scope) == 0
    assert folders(tmp) == []
  end

  test "Clay Local makes any number" do
    %{scope: scope} = account(:credits)
    put_env(:hosted, false)
    for title <- ~w(Hook Shelf Bin), do: assert({:ok, _project} = Projects.create(scope, title))
  end

  test "the make bar at the limit says so and stays on the projects page", %{conn: conn} do
    %{user: user, scope: scope} = account(:credits)
    for title <- ~w(Hook Shelf), do: {:ok, _project} = Projects.create(scope, title)

    {:ok, view, _html} = live(log_in_user(conn, user), ~p"/")
    view |> form("#make", %{"text" => "A wall hook for a 19 mm cleat"}) |> render_submit()

    assert has_element?(
             view,
             "#flash-error",
             "2-project limit: open one of yours"
           )

    assert rows(scope) == 2
  end
end
