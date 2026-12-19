defmodule Clay.DatabaseRuntimeTest do
  # shared: runtime configuration reads and changes the process environment
  use Clay.TestCase, async: false
  @moduletag area: :runner

  import ExUnit.CaptureLog

  @runtime Path.expand("../../config/runtime.exs", __DIR__)
  @env_vars ~w(DATABASE_URL DATABASE_CA_CERT_FILE SECRET_KEY_BASE CLAY_MAIL_FROM)

  setup do
    previous = Map.new(@env_vars, &{&1, System.get_env(&1)})
    System.put_env("DATABASE_URL", "ecto://local@localhost/prod_p7_postgres_foundation_test")
    System.put_env("CLAY_MAIL_FROM", "test@example.com")
    System.put_env("SECRET_KEY_BASE", String.duplicate("test", 16))
    System.delete_env("DATABASE_CA_CERT_FILE")

    on_exit(fn ->
      for {key, value} <- previous do
        if value, do: System.put_env(key, value), else: System.delete_env(key)
      end
    end)

    :ok
  end

  test "production verifies the database certificate and hostname using system CAs" do
    config = repo_config(:prod)

    assert config[:ssl][:verify] == :verify_peer
    assert [_ | _] = config[:ssl][:cacerts]
    assert is_function(config[:ssl][:customize_hostname_check][:match_fun], 2)
    assert repo_config(:dev)[:ssl] == nil
    assert repo_config(:test)[:ssl] == nil
  end

  test "control-plane connections suppress database row details and parameter logging" do
    for env <- [:dev, :test, :prod] do
      parameters = repo_config(env)[:parameters]
      assert parameters[:log_error_verbosity] == "terse"
      assert parameters[:log_parameter_max_length] == "0"
      assert parameters[:log_parameter_max_length_on_error] == "0"
    end
  end

  test "an ssl=true URL preserves verified TLS and other URL options" do
    System.put_env(
      "DATABASE_URL",
      "ecto://local@localhost/prod_p7_postgres_foundation_test?ssl=true&timeout=5000"
    )

    config = repo_config(:prod)
    assert URI.parse(config[:url]).query == "timeout=5000"

    {:ok, effective} = Ecto.Repo.Supervisor.init_config(:supervisor, Clay.Repo, :clay, config)
    assert effective[:ssl][:verify] == :verify_peer
    assert effective[:timeout] == 5000
  end

  test "a production URL cannot disable TLS" do
    System.put_env(
      "DATABASE_URL",
      "ecto://local@localhost/prod_p7_postgres_foundation_test?ssl=false"
    )

    assert_raise RuntimeError, "DATABASE_URL cannot disable TLS in production", fn ->
      repo_config(:prod)
    end
  end

  @tag :tmp_dir
  test "a configured database CA bundle replaces the system trust store", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "database-ca.pem")
    System.put_env("DATABASE_CA_CERT_FILE", path)

    config = repo_config(:prod)
    assert config[:ssl][:cacertfile] == path
    refute Keyword.has_key?(config[:ssl], :cacerts)
    assert config[:ssl][:verify] == :verify_peer
  end

  test "production connection closes when the server refuses TLS without sending credentials" do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    on_exit(fn -> :gen_tcp.close(listener) end)
    {:ok, {_ip, port}} = :inet.sockname(listener)
    test_pid = self()

    System.put_env(
      "DATABASE_URL",
      "ecto://local@localhost:#{port}/prod_p7_postgres_foundation_test"
    )

    config = repo_config(:prod)
    {:ok, options} = Ecto.Repo.Supervisor.init_config(:supervisor, Clay.Repo, :clay, config)

    capture_log(fn ->
      start_supervised!(
        {Task,
         fn ->
           {:ok, socket} = :gen_tcp.accept(listener, to_timeout(second: 5))

           try do
             {:ok, request} = :gen_tcp.recv(socket, 8, to_timeout(second: 5))
             send(test_pid, {:ssl_request, request})
             :ok = :gen_tcp.send(socket, "N")
             send(test_pid, {:after_tls_refusal, :gen_tcp.recv(socket, 5, to_timeout(second: 5))})
             send(test_pid, {:after_termination, :gen_tcp.recv(socket, 0, to_timeout(second: 5))})
           after
             :gen_tcp.close(socket)
           end
         end}
      )

      start_supervised!(
        {Postgrex,
         Keyword.merge(options,
           pool: DBConnection.ConnectionPool,
           pool_size: 1,
           backoff_type: :stop
         )}
      )

      assert_receive {:ssl_request, <<8::32, 80_877_103::32>>}, to_timeout(second: 5)
      assert_receive {:after_tls_refusal, {:ok, <<?X, 4::32>>}}, to_timeout(second: 5)
      assert_receive {:after_termination, {:error, :closed}}, to_timeout(second: 5)
      stop_supervised(Postgrex)
    end)
  end

  defp repo_config(env) do
    @runtime
    |> Config.Reader.read!(env: env, target: :host)
    |> Keyword.fetch!(:clay)
    |> Keyword.fetch!(Clay.Repo)
  end
end
