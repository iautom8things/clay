defmodule ClayWeb.AccountDataControllerTest do
  use ClayWeb.ConnCase, async: true
  @moduletag area: :runner
  import Clay.AccountsFixtures
  alias Clay.{Accounts, Repo}
  alias Clay.Accounts.{Scope, Tenant}
  alias Clay.Retention.ExportJob
  use Oban.Testing, repo: Clay.Repo

  @tag :no_sandbox
  test "guests cannot export or request account deletion", %{conn: conn} do
    assert conn |> get(~p"/users/export") |> redirected_to() == ~p"/users/log-in"
    assert conn |> delete(~p"/users/account") |> redirected_to() == ~p"/users/log-in"
  end

  test "the export builds in the background, then downloads privately ignoring a tenant ID", %{
    conn: conn
  } do
    user = user_fixture()
    other = user_fixture()
    conn = log_in_user(conn, user)
    path = ~p"/users/export?tenant_id=#{other.tenant_id}"

    for _ <- 1..2 do
      pending = get(conn, path)
      assert response(pending, 202) =~ "being prepared"
      assert get_resp_header(pending, "retry-after") == ["30"]
      assert get_resp_header(pending, "cache-control") == ["no-store"]
    end

    assert [%{args: %{"tenant_id" => tenant}}] = all_enqueued(worker: ExportJob)
    assert tenant == user.tenant_id
    assert %{success: 1} = Oban.drain_queue(queue: :exports)

    for _ <- 1..2 do
      ready = get(conn, path)
      assert get_resp_header(ready, "cache-control") == ["no-store"]

      assert get_resp_header(ready, "content-disposition") == [
               ~s(attachment; filename="clay-data.zip")
             ]

      {:ok, files} = :zip.extract(response(ready, 200), [:memory])
      json = files |> Map.new() |> Map.fetch!(~c"account.json") |> Jason.decode!()
      assert json["user"]["id"] == user.id
      refute String.contains?(Jason.encode!(json), other.email)
    end

    assert all_enqueued(worker: ExportJob) == []
  end

  test "each tenant may start three builds an hour, and repeats queue behind other tenants", %{
    conn: conn
  } do
    user = user_fixture()
    conn = log_in_user(conn, user)

    for priority <- 0..2 do
      assert response(get(conn, ~p"/users/export"), 202)
      assert [%{priority: ^priority}] = all_enqueued(worker: ExportJob)
      assert %{success: 1} = Oban.drain_queue(queue: :exports)
      File.rm!(archive(user))
    end

    limited = get(conn, ~p"/users/export")
    assert response(limited, 429) =~ "Too many attempts"
    assert [seconds] = get_resp_header(limited, "retry-after")
    assert String.to_integer(seconds) > 60
    assert all_enqueued(worker: ExportJob) == []

    assert {:ok, :pending} = ExportJob.request(Scope.for_user(user_fixture()))
    assert [%{priority: 0}] = all_enqueued(worker: ExportJob)
  end

  test "a failed export is reported once and the next request starts again", %{conn: conn} do
    user = user_fixture()
    other = user_fixture()
    conn = log_in_user(conn, user)

    Oban.insert!(ExportJob.new(%{tenant_id: user.tenant_id, user_id: other.id}))
    assert %{cancelled: 1} = Oban.drain_queue(queue: :exports)
    refute File.exists?(archive(other))

    Oban.insert!(ExportJob.new(%{tenant_id: user.tenant_id, user_id: user.id}))
    |> Ecto.Changeset.change(state: "discarded", attempted_at: DateTime.utc_now())
    |> Repo.update!()

    assert response(get(conn, ~p"/users/export"), 503) =~ "could not be completed"
    assert response(get(conn, ~p"/users/export"), 202)
  end

  test "a build Oban stopped at its timeout is reported as failed, not pending", %{conn: conn} do
    user = user_fixture()
    conn = log_in_user(conn, user)
    assert response(get(conn, ~p"/users/export"), 202)

    # Oban records a job it kills at `timeout/1` as discarded after one attempt.
    Repo.update_all(Oban.Job, set: [state: "discarded", attempted_at: DateTime.utc_now()])

    assert response(get(conn, ~p"/users/export"), 503) =~ "could not be completed"
    assert response(get(conn, ~p"/users/export"), 202)
    assert [%{state: "available"}] = all_enqueued(worker: ExportJob)
  end

  test "a build orphaned mid-run by a deploy or crash stops blocking new exports", %{conn: conn} do
    user = user_fixture()
    conn = log_in_user(conn, user)
    assert response(get(conn, ~p"/users/export"), 202)

    Repo.update_all(Oban.Job,
      set: [state: "executing", attempted_at: DateTime.add(DateTime.utc_now(), -14, :minute)]
    )

    assert response(get(conn, ~p"/users/export"), 202)
    assert [%{state: "executing"}] = Repo.all(Oban.Job)

    Repo.update_all(Oban.Job,
      set: [attempted_at: DateTime.add(DateTime.utc_now(), -21, :minute)]
    )

    assert response(get(conn, ~p"/users/export"), 503) =~ "could not be completed"
    assert response(get(conn, ~p"/users/export"), 202)
    assert [%{state: "available"}] = all_enqueued(worker: ExportJob)
  end

  test "concurrent requests queue one build and spend one of the tenant's builds" do
    user = user_fixture()
    scope = Scope.for_user(user)

    assert [{:ok, :pending}, {:ok, :pending}] =
             [scope, scope]
             |> Enum.map(&Task.async(fn -> ExportJob.request(&1) end))
             |> Task.await_many()

    assert [_] = all_enqueued(worker: ExportJob)
    assert :ok = Clay.RateLimiter.check_account(:exports, user.tenant_id)
    assert :ok = Clay.RateLimiter.check_account(:exports, user.tenant_id)
    assert {:error, {:rate_limited, _}} = Clay.RateLimiter.check_account(:exports, user.tenant_id)
  end

  test "finished archives expire after an hour" do
    user = user_fixture()
    assert {:ok, :pending} = ExportJob.request(Scope.for_user(user))
    assert %{success: 1} = Oban.drain_queue(queue: :exports)
    assert {:ok, {:ready, path}} = ExportJob.request(Scope.for_user(user))

    File.touch!(path, System.os_time(:second) - 3601)
    assert :ok = perform_job(ExportJob, %{sweep: true})
    refute File.exists?(path)
  end

  test "deletion signs out the owner and ignores a submitted tenant ID", %{conn: conn} do
    user = user_fixture()
    other = user_fixture()
    conn = log_in_user(conn, user)
    token = get_session(conn, :user_token)
    conn = delete(conn, ~p"/users/account", %{tenant_id: other.tenant_id})
    assert redirected_to(conn) == ~p"/users/log-in"
    assert get_session(conn, :user_token) == nil
    assert Accounts.get_user_by_session_token(token) == nil
    assert Repo.get!(Tenant, user.tenant_id).deletion_requested_at
    assert Repo.get!(Tenant, other.tenant_id).deletion_requested_at == nil
  end

  defp archive(user),
    do: Path.join(Application.fetch_env!(:clay, :export_dir), "#{user.tenant_id}.#{user.id}.zip")
end
