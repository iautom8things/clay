defmodule ClayWeb.ConnCase do
  @moduledoc """
  This module defines the test case to be used by
  tests that require setting up a connection.

  Such tests rely on `Phoenix.ConnTest` and also
  import other functionality to make it easier
  to build common data structures and query the data layer.

  Finally, if the test case interacts with the database,
  we enable the SQL sandbox, so changes done to the database
  are reverted at the end of every test. If you are using
  PostgreSQL, you can even run database tests asynchronously
  by setting `use ClayWeb.ConnCase, async: true`, although
  this option is not recommended for other databases.
  """

  use ExUnit.CaseTemplate

  using do
    quote do
      @before_compile Clay.TestTiers
      # The default endpoint for testing
      @endpoint ClayWeb.Endpoint

      use ClayWeb, :verified_routes

      # Import conveniences for testing with connections
      import Plug.Conn
      import Phoenix.ConnTest
      import ClayWeb.ConnCase
    end
  end

  setup tags do
    # Pure HTTP paths can opt out of waiting for a database connection.
    unless tags[:no_sandbox], do: Clay.DataCase.setup_sandbox(tags)
    n = System.unique_integer([:positive])

    ip =
      {10, Bitwise.band(Bitwise.bsr(n, 16), 255), Bitwise.band(Bitwise.bsr(n, 8), 255),
       Bitwise.band(n, 255)}

    {:ok, conn: %{Phoenix.ConnTest.build_conn() | remote_ip: ip}}
  end

  @doc """
  Setup helper that registers and logs in users.

      setup :register_and_log_in_user

  It stores an updated connection and a registered user in the
  test context.
  """
  def register_and_log_in_user(%{conn: conn} = context) do
    user = Clay.AccountsFixtures.user_fixture()
    scope = Clay.Accounts.Scope.for_user(user)

    opts =
      context
      |> Map.take([:token_authenticated_at])
      |> Enum.into([])

    %{conn: log_in_user(conn, user, opts), user: user, scope: scope}
  end

  def register_and_log_in_local_owner(%{conn: conn}) do
    user = Clay.Accounts.local_owner!()
    %{conn: log_in_user(conn, user), user: user, scope: Clay.Accounts.Scope.for_user(user)}
  end

  @doc """
  Logs the given `user` into the `conn`.

  It returns an updated `conn`.
  """
  def log_in_user(conn, user, opts \\ []) do
    token = Clay.Accounts.generate_user_session_token(user)

    maybe_set_token_authenticated_at(token, opts[:token_authenticated_at])

    conn
    |> Phoenix.ConnTest.init_test_session(%{})
    |> Plug.Conn.put_session(:user_token, token)
  end

  defp maybe_set_token_authenticated_at(_token, nil), do: nil

  defp maybe_set_token_authenticated_at(token, authenticated_at) do
    Clay.AccountsFixtures.override_token_authenticated_at(token, authenticated_at)
  end
end
