defmodule Clay.Gateway.RepoTest do
  # shared: committed gateway rows read through unboxed sandbox connections
  use Clay.GatewayCase, async: false
  @moduletag area: :runner

  alias Clay.Gateway.Repo

  test "a malformed runner session never reaches the database" do
    assert {:error, :invalid_session} = Clay.Runner.session_state(Repo, "malformed")
  end

  test "screening refuses a reservation it cannot load" do
    assert {:error, :screening_unavailable} =
             Clay.Gateway.Screening.run(%{id: Ecto.UUID.generate()}, %{"input" => []}, self())

    assert {:error, :screening_unavailable} =
             Clay.Gateway.Screening.run(%{id: "malformed"}, %{"input" => []}, self())

    refute_received {:gateway_screened, _}
  end

  test "the real login can read only worker_commands across every application table" do
    %{rows: tables} =
      owner(fn ->
        Clay.Repo.query!("""
        SELECT quote_ident(n.nspname) || '.' || quote_ident(c.relname)
        FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE c.relkind IN ('r', 'p', 'v', 'm', 'f')
          AND n.nspname NOT IN ('pg_catalog', 'information_schema')
          AND n.nspname NOT LIKE 'pg_%'
        """)
      end)

    assert length(tables) > 20

    for [table] <- tables do
      if table == "public.worker_commands" do
        assert {:ok, _} = Repo.query("SELECT * FROM #{table} LIMIT 0")
      else
        assert {:error, %Postgrex.Error{postgres: %{code: :insufficient_privilege}}} =
                 Repo.query("SELECT * FROM #{table} LIMIT 0")
      end
    end

    for sql <- [
          "INSERT INTO worker_commands DEFAULT VALUES",
          "UPDATE worker_commands SET kind = 'stop'",
          "DELETE FROM worker_commands",
          "CREATE TABLE public.gateway_escape(id int)",
          "CREATE TEMP TABLE gateway_escape(id int)",
          "SELECT public.release($1::uuid, $2::uuid)"
        ] do
      params =
        if String.contains?(sql, "$1"),
          do: [Ecto.UUID.bingenerate(), Ecto.UUID.bingenerate()],
          else: []

      assert {:error, %Postgrex.Error{postgres: %{code: :insufficient_privilege}}} =
               Repo.query(sql, params)
    end
  end

  test "exactly the eight definer functions are executable" do
    %{rows: functions} =
      Repo.query!("""
      SELECT p.proname, p.prosecdef FROM pg_proc p
      JOIN pg_namespace n ON n.oid = p.pronamespace
      WHERE n.nspname = 'public' AND has_function_privilege(p.oid, 'EXECUTE')
      ORDER BY p.proname
      """)

    assert functions == [
             ["append_worker_event", true],
             ["consume_bootstrap", true],
             ["record_screen_decision", true],
             ["reserve", true],
             ["screen_request", true],
             ["session_credential", true],
             ["session_state", true],
             ["settle", true]
           ]
  end

  test "new tables and functions do not gain access through PUBLIC defaults" do
    owner(fn ->
      try do
        Clay.Repo.query!("CREATE TABLE public.gateway_future(id bigint)")

        Clay.Repo.query!(
          "CREATE FUNCTION public.gateway_future() RETURNS integer LANGUAGE sql AS 'SELECT 1'"
        )

        assert {:error, %Postgrex.Error{postgres: %{code: :insufficient_privilege}}} =
                 Repo.query("SELECT * FROM gateway_future")

        assert {:error, %Postgrex.Error{postgres: %{code: :insufficient_privilege}}} =
                 Repo.query("SELECT gateway_future()")
      after
        Clay.Repo.query!("DROP FUNCTION IF EXISTS public.gateway_future()")
        Clay.Repo.query!("DROP TABLE IF EXISTS public.gateway_future")
      end
    end)
  end

  test "startup rejects direct and PUBLIC column grants, extra functions and role membership", %{
    connection_options: options
  } do
    connection = start_supervised!({Postgrex, options})
    assert :ok = Repo.check_role!(connection)

    for {grant, revoke} <- [
          {"GRANT SELECT ON users TO #{Repo.role()}",
           "REVOKE SELECT ON users FROM #{Repo.role()}"},
          {"GRANT SELECT(email) ON users TO PUBLIC", "REVOKE SELECT(email) ON users FROM PUBLIC"},
          {"GRANT EXECUTE ON FUNCTION public.release(uuid,uuid) TO PUBLIC",
           "REVOKE EXECUTE ON FUNCTION public.release(uuid,uuid) FROM PUBLIC"},
          {"GRANT pg_read_all_data TO #{Repo.role()}",
           "REVOKE pg_read_all_data FROM #{Repo.role()}"},
          {"ALTER FUNCTION public.session_state(uuid) SECURITY INVOKER",
           "ALTER FUNCTION public.session_state(uuid) SECURITY DEFINER"}
        ] do
      owner(fn ->
        try do
          Clay.Repo.query!(grant)

          assert_raise RuntimeError,
                       "Gateway Repo requires a nonprivileged #{Repo.role()} login",
                       fn -> Repo.check_role!(connection) end
        after
          Clay.Repo.query!(revoke)
        end
      end)

      assert :ok = Repo.check_role!(connection)
    end
  end

  test "an owner login cannot disguise itself with SET ROLE" do
    options =
      Clay.Repo.config()
      |> Keyword.take([:hostname, :port, :database, :username, :password, :ssl, :ssl_opts])

    connection = start_supervised!({Postgrex, options})
    Postgrex.query!(connection, "SET ROLE #{Repo.role()}", [])

    assert_raise RuntimeError, "Gateway Repo requires a nonprivileged #{Repo.role()} login", fn ->
      Repo.check_role!(connection)
    end
  end

  defp owner(fun), do: Ecto.Adapters.SQL.Sandbox.unboxed_run(Clay.Repo, fun)
end
