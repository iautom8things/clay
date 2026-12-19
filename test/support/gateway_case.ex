defmodule Clay.GatewayCase do
  @moduledoc """
  Gateway tests connect as the real gateway login, so their writes are committed.

  The login is installed once per run under a per-database name
  (`Clay.Gateway.Repo.role/0`). Each module must delete the `screen_decisions`
  rows it commits; a leak fails the module instead of a later count elsewhere.
  """
  use ExUnit.CaseTemplate

  using do
    quote do
      @before_compile Clay.TestTiers
    end
  end

  setup_all do
    first_leak = unboxed(fn -> next_decision_id() end)

    on_exit(fn ->
      leaked =
        unboxed(fn ->
          Clay.Repo.query!("SELECT count(*) FROM screen_decisions WHERE id >= $1", [first_leak])
        end)

      if leaked.rows != [[0]] do
        raise "gateway tests left #{hd(hd(leaked.rows))} screen_decisions rows behind"
      end
    end)

    %{gateway_password: password()}
  end

  setup %{gateway_password: password} do
    tasks = Clay.TestTasks.snapshot()
    on_exit(fn -> Clay.TestTasks.cleanup(tasks) end)
    config = Clay.Repo.config()

    options =
      config
      |> Keyword.take([:hostname, :port, :database, :ssl, :ssl_opts])
      |> Keyword.put(:username, Clay.Gateway.Repo.role())
      |> Keyword.put(:password, password)

    ExUnit.Callbacks.start_supervised!({Clay.Gateway.Repo, options ++ [pool_size: 1]})
    Clay.Gateway.Repo.query!("SELECT 1")
    %{connection_options: options}
  end

  defp password do
    with nil <- :persistent_term.get({__MODULE__, :password}, nil) do
      password = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

      unboxed(fn ->
        :ok = Clay.Release.install_gateway_role()

        %{rows: [[sql]]} =
          Clay.Repo.query!(
            "SELECT format('ALTER ROLE %I PASSWORD %L', $1::text, $2::text)",
            [Clay.Gateway.Repo.role(), password],
            log: false
          )

        Clay.Repo.query!(sql, [], log: false)
      end)

      :persistent_term.put({__MODULE__, :password}, password)
      password
    end
  end

  defp next_decision_id do
    %{rows: [[id]]} = Clay.Repo.query!("SELECT coalesce(max(id), 0) + 1 FROM screen_decisions")
    id
  end

  defp unboxed(fun), do: Ecto.Adapters.SQL.Sandbox.unboxed_run(Clay.Repo, fun)
end
