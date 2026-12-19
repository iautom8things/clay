defmodule Clay.AWS.InstanceRoleTest do
  use Clay.TestCase, async: true
  @moduletag area: :runner

  import ExUnit.CaptureLog
  alias Clay.AWS.InstanceRole
  alias Clay.FakeIMDS

  @now ~U[2026-11-09 12:00:00Z]
  @token_path "/latest/api/token"
  @roles_path "/latest/meta-data/iam/security-credentials/"
  @keys_path @roles_path <> "clay-control"

  setup do
    %{name: :"instance_role_#{System.unique_integer([:positive])}"}
  end

  defp start(name, transport, opts \\ []) do
    owner = self()

    options =
      if is_list(transport),
        do: [endpoint: "http://imds.test", request_options: transport],
        else: [endpoint: transport]

    schedule = fn pid, delay ->
      send(owner, {:refresh_in, name, delay})
      Process.send_after(pid, :refresh, delay)
    end

    start_supervised!(
      {InstanceRole,
       Keyword.merge(
         [name: name, timeout: 5_000, clock: fn -> @now end, schedule: schedule] ++ options,
         opts
       )},
      id: name
    )
  end

  # capture_log takes every process's lines, and other tests run alongside:
  # keep the server's own.
  defp start_logged(name, url, opts \\ []) do
    {pid, log} = with_log([metadata: [:pid]], fn -> start(name, url, opts) end)
    own = "pid=#{:erlang.pid_to_list(pid)}"
    log |> String.split("\n") |> Enum.filter(&String.contains?(&1, own)) |> Enum.join("\n")
  end

  defp keys(id, seconds) do
    FakeIMDS.keys(id, "secret-#{id}", "token-#{id}", seconds)
    |> Map.put("Expiration", @now |> DateTime.add(seconds) |> DateTime.to_iso8601())
  end

  defp expected(id),
    do: %{access_key_id: id, secret_access_key: "secret-#{id}", session_token: "token-#{id}"}

  # Observe the scheduled delay before wall-clock scheduling can erode it.
  defp next_refresh(name) do
    assert_received {:refresh_in, ^name, delay}
    delay
  end

  defp refresh(name) do
    send(name, :refresh)
    :sys.get_state(name)
  end

  test "fetches the role's keys with an IMDSv2 token and refreshes 15 minutes before they expire",
       %{name: name} do
    {_agent, url} = FakeIMDS.start_plug!(keys("ROLEKEY1", 3600))
    start(name, url)

    assert InstanceRole.credentials(name) == {:ok, expected("ROLEKEY1")}
    assert_received {:imds, "PUT", @token_path}
    assert_received {:imds, "GET", @roles_path}
    assert_received {:imds, "GET", @keys_path}

    assert next_refresh(name) in to_timeout(minute: 44)..to_timeout(minute: 45)

    assert InstanceRole.put_credentials(%{bucket: "b", credentials: :instance_role}, name) ==
             {:ok, Map.merge(%{bucket: "b", credentials: :instance_role}, expected("ROLEKEY1"))}
  end

  test "keys inside the refresh margin are replaced by IMDS's next set", %{name: name} do
    {agent, url} = FakeIMDS.start_plug!(keys("ROLEKEY1", 600))
    start(name, url)

    # Ten minutes left is still usable, and IMDS is asked again in 30 seconds.
    assert {:ok, %{access_key_id: "ROLEKEY1"}} = InstanceRole.credentials(name)
    assert next_refresh(name) in to_timeout(second: 29)..to_timeout(second: 30)

    FakeIMDS.set(agent, keys("ROLEKEY2", 3600))
    refresh(name)
    assert InstanceRole.credentials(name) == {:ok, expected("ROLEKEY2")}
    assert next_refresh(name) > to_timeout(minute: 44)
  end

  test "keys about to stop being handed out are looked at again a second after, not 30",
       %{name: name} do
    {agent, url} = FakeIMDS.start_plug!(keys("ROLEKEY1", 310))
    start(name, url)

    # Five minutes and ten seconds left: AWS has the next set ten seconds from now.
    assert {:ok, %{access_key_id: "ROLEKEY1"}} = InstanceRole.credentials(name)
    assert next_refresh(name) in to_timeout(second: 9)..to_timeout(second: 11)

    FakeIMDS.set(agent, keys("ROLEKEY2", 3600))
    refresh(name)
    assert InstanceRole.credentials(name) == {:ok, expected("ROLEKEY2")}
  end

  test "a refresh sent by hand replaces the scheduled one, and a stray message is ignored",
       %{name: name} do
    {_agent, url} = FakeIMDS.start_plug!(keys("ROLEKEY1", 3600))
    pid = start(name, url)
    scheduled = :sys.get_state(name).timer
    assert next_refresh(name) == to_timeout(minute: 45)

    refresh(name)
    refute Process.read_timer(scheduled)
    assert next_refresh(name) > to_timeout(minute: 44)

    send(name, :stray)
    _ = :sys.get_state(name)
    assert Process.whereis(name) == pid
    assert InstanceRole.credentials(name) == {:ok, expected("ROLEKEY1")}
  end

  test "keys with under five minutes left, a presigned URL's life, are never handed out",
       %{name: name} do
    {agent, url} = FakeIMDS.start_plug!(keys("ROLEKEY1", 240))
    start(name, url)
    assert InstanceRole.credentials(name) == {:error, :aws_credentials_unavailable}

    assert InstanceRole.put_credentials(%{credentials: :instance_role}, name) ==
             {:error, :aws_credentials_unavailable}

    FakeIMDS.set(agent, keys("ROLEKEY2", 360))
    refresh(name)
    assert {:ok, %{access_key_id: "ROLEKEY2"}} = InstanceRole.credentials(name)
  end

  test "with IMDS down it still starts, hands out nothing and picks keys up once IMDS answers",
       %{name: name} do
    {agent, url} = FakeIMDS.start_plug!(:down)

    log = start_logged(name, url)
    assert log =~ "aws_credentials_failed"
    assert log =~ "status: 503"
    assert InstanceRole.credentials(name) == {:error, :aws_credentials_unavailable}
    assert next_refresh(name) <= to_timeout(second: 30)

    FakeIMDS.set(agent, keys("ROLEKEY1", 3600))
    refresh(name)
    assert InstanceRole.credentials(name) == {:ok, expected("ROLEKEY1")}
  end

  test "IMDS failing at a refresh keeps the keys that are still valid", %{name: name} do
    {agent, url} = FakeIMDS.start_plug!(keys("ROLEKEY1", 3600))
    start(name, url)

    assert next_refresh(name) == to_timeout(minute: 45)
    FakeIMDS.set(agent, :down)
    capture_log(fn -> refresh(name) end)
    assert InstanceRole.credentials(name) == {:ok, expected("ROLEKEY1")}
    assert next_refresh(name) <= to_timeout(second: 30)
  end

  test "a role document that isn't a success is refused", %{name: name} do
    {_agent, url} =
      FakeIMDS.start_plug!(%{keys("ROLEKEY1", 3600) | "Code" => "AssumeRoleUnauthorizedAccess"})

    log = start_logged(name, url)
    assert log =~ "status: 200"
    assert log =~ "outcome: :error"
    assert InstanceRole.credentials(name) == {:error, :aws_credentials_unavailable}
  end

  test "an IMDS that never answers logs a timeout, in fields the redactor keeps",
       %{name: name} do
    # Connections are taken but never answered, as a hop limit drops IMDS's replies.
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    on_exit(fn -> :gen_tcp.close(socket) end)

    log = start_logged(name, "http://127.0.0.1:#{port}", timeout: 1_000)
    assert log =~ "aws_credentials_failed"
    assert log =~ "outcome: :timeout"
    refute log =~ "REDACTED"
    assert InstanceRole.credentials(name) == {:error, :aws_credentials_unavailable}
  end

  test "without a running server nothing is handed out; configs with their own keys pass through" do
    assert InstanceRole.credentials(:no_instance_role) == {:error, :aws_credentials_unavailable}

    assert InstanceRole.put_credentials(%{credentials: :instance_role}, :no_instance_role) ==
             {:error, :aws_credentials_unavailable}

    static = %{bucket: "b", access_key_id: "AKID", secret_access_key: "secret"}
    assert InstanceRole.put_credentials(static, :no_instance_role) == {:ok, static}
  end
end
