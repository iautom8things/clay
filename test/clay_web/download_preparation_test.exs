defmodule ClayWeb.DownloadPreparationTest do
  # shared: application config download_origin, hosted, project_storage, workspace is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :storage

  alias Clay.{Downloads, Projects, Storage}

  @moduletag :tmp_dir
  @file_bytes 100_000_000

  setup %{tmp_dir: tmp} do
    keys = [:workspace, :hosted, :download_origin, :project_storage]
    previous = Map.new(keys, &{&1, Application.fetch_env(:clay, &1)})

    server =
      start_supervised!(
        {Bandit,
         plug: {Clay.DownloadHeadGate, self()}, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)

    Application.put_env(:clay, :workspace, tmp)
    Application.put_env(:clay, :hosted, true)
    Application.put_env(:clay, :download_origin, "https://download.clay.test")

    Application.put_env(:clay, :project_storage, {
      Storage.S3,
      %{
        endpoint: "http://127.0.0.1:#{port}",
        bucket: "preparation-test",
        region: "us-east-1",
        access_key_id: "local",
        secret_access_key: "local-test"
      }
    })

    on_exit(fn ->
      for {key, value} <- previous do
        case value do
          {:ok, value} -> Application.put_env(:clay, key, value)
          :error -> Application.delete_env(:clay, key)
        end
      end
    end)

    clients =
      for n <- 1..3 do
        user = Clay.AccountsFixtures.user_fixture()
        actor = Clay.Accounts.Scope.for_user(user)
        # A hosted project holds one of its account's project slots.
        Clay.Test.Hosted.allowance(actor)
        {:ok, project} = Projects.create(actor, "Download #{n}")
        path = Path.join(project.dir, "large.stl")

        {:ok, :ok} =
          File.open(path, [:write, :binary], fn file ->
            {:ok, _} = :file.position(file, @file_bytes - 1)
            IO.binwrite(file, <<0>>)
          end)

        {log_in_user(build_conn(), user), Downloads.file_url(project, "large.stl")}
      end

    %{clients: clients, requests: start_supervised!({Task.Supervisor, name: nil})}
  end

  test "concurrent large authenticated GETs cannot retain files beyond the global byte budget", %{
    clients: [{conn_a, url_a}, {conn_b, url_b}, {conn_c, url_c}],
    requests: requests
  } do
    existing = Task.Supervisor.children(Clay.TaskSup)
    first = Task.Supervisor.async_nolink(requests, fn -> get(conn_a, url_a) end)
    assert_receive {:preparation_head, head_a}, to_timeout(second: 10)
    second = Task.Supervisor.async_nolink(requests, fn -> get(conn_b, url_b) end)
    assert_receive {:preparation_head, head_b}, to_timeout(second: 10)

    try do
      reject_without_reads(requests, [{conn_a, url_a}, {conn_b, url_b}, {conn_c, url_c}])

      refute_receive {:preparation_head, _}
      workers = Task.Supervisor.children(Clay.TaskSup) -- existing
      assert length(workers) == 2

      retained =
        for pid <- workers do
          {:binary, binaries} = Process.info(pid, :binary)
          bytes = Enum.sum(for {_, size, _} <- binaries, size >= @file_bytes, do: size)
          assert bytes >= @file_bytes
          bytes
        end

      assert Enum.sum(retained) <= 300_000_001

      for request <- [first, second] do
        {:binary, binaries} = Process.info(request.pid, :binary)
        refute Enum.any?(binaries, fn {_, size, _} -> size >= @file_bytes end)
      end
    after
      send(head_a, :release)
      send(head_b, :release)
      assert Task.await(first, to_timeout(second: 10)).status == 404
      assert Task.await(second, to_timeout(second: 10)).status == 404
    end

    retry = Task.Supervisor.async_nolink(requests, fn -> get(conn_c, url_c) end)
    assert_receive {:preparation_head, head_c}, to_timeout(second: 10)
    send(head_c, :release)
    assert Task.await(retry, to_timeout(second: 10)).status == 404
  end

  defp reject_without_reads(supervisor, clients) do
    trace = :trace.session_create(:download_preparation_reads, self(), [])
    :trace.function(trace, {Clay.Downloads.Reader, :read, 2}, true, [])

    try do
      requests =
        for {conn, url} <- clients, _ <- 1..4 do
          Task.Supervisor.async_nolink(supervisor, fn ->
            receive do
              :go -> get(conn, url)
            end
          end)
        end

      for request <- requests do
        :trace.process(trace, request.pid, true, [:call, :set_on_spawn])
        send(request.pid, :go)
      end

      for request <- requests, do: assert(Task.await(request).status == 404)
      delivered = :trace.delivered(trace, :all)
      assert_receive {:trace_delivered, :all, ^delivered}
      refute_receive {:trace, _, :call, {Clay.Downloads.Reader, :read, _}}
    after
      :trace.session_destroy(trace)
    end
  end
end
