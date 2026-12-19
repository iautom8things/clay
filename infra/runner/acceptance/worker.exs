defmodule Clay.RunnerAcceptance do
  alias Clay.Runner.Client

  def run do
    {:ok, _} = Application.ensure_all_started(:clay)
    nil = Process.whereis(Clay.Repo)
    nil = Process.whereis(Clay.Gateway.Repo)
    nil = Process.whereis(ClayWeb.Endpoint)

    {:ok, %{"capability" => capability, "session_id" => session_id}} =
      Clay.Runner.Bootstrap.exchange(
        "https://gateway.clay.internal:444/runner/bootstrap",
        transport_opts: [cacertfile: "/certs/ca.pem"]
      )

    nil = System.get_env("CLAY_BOOTSTRAP_TOKEN")

    {:ok, client} =
      Clay.Runner.start_client(
        url: "wss://gateway.clay.internal:444/runner/websocket",
        capability: capability,
        session_id: session_id,
        outbox_path: "/work/outbox.json",
        owner: self(),
        transport_opts: [cacertfile: "/certs/ca.pem"]
      )

    loop(client, 0, nil)
  end

  defp loop(client, ready_count, turn) do
    receive do
      {:runner_ready, ^client, _} ->
        write("/work/ready_count", Integer.to_string(ready_count + 1))
        loop(client, ready_count + 1, turn)

      {:runner_command, ^client, %{"kind" => "turn", "seq" => seq, "payload" => payload}} ->
        for invalid <- [
              %{"text" => <<0>>},
              %{("bad" <> <<0>>) => "value"},
              %{"nested" => [%{"text" => <<0>>}]}
            ] do
          {:error, :invalid_payload} = Client.emit(client, "progress", invalid)
        end

        write("/work/nul_rejections", "3")

        {:error, :invalid_payload} =
          Client.emit(client, "progress", %{"text" => String.duplicate("x", 65_526)})

        {:ok, 1} =
          Client.emit(client, "progress", %{"text" => String.duplicate("x", 65_525)})

        loop(client, ready_count, {seq, payload})

      {:runner_event_ack, ^client, 1} ->
        unless File.exists?("/work/progress_ack") do
          write("/work/progress_ack", "1")
          Process.send_after(self(), :finish, to_timeout(millisecond: 100))
        end

        loop(client, ready_count, turn)

      :finish ->
        if File.exists?("/work/finish") do
          {seq, payload} = turn
          {:ok, 2} = Client.emit(client, "chat", %{"text" => payload["text"]})
          {:ok, 3} = Client.emit(client, "turn_completed", %{})
          {:ok, 4} = Client.acknowledge(client, seq)
          loop(client, ready_count, nil)
        else
          Process.send_after(self(), :finish, to_timeout(millisecond: 100))
          loop(client, ready_count, turn)
        end

      {:runner_command, ^client, %{"kind" => "checkpoint", "seq" => seq}} ->
        {:ok, 5} =
          Client.emit(client, "checkpoint", %{"sha256" => String.duplicate("0", 64), "size" => 1})

        {:ok, 6} = Client.acknowledge(client, seq)
        loop(client, ready_count, turn)

      {:runner_command, ^client, %{"kind" => "stop", "seq" => seq}} ->
        {:ok, 7} = Client.emit(client, "stopped", %{})
        {:ok, 8} = Client.acknowledge(client, seq)
        loop(client, ready_count, turn)

      {:runner_event_ack, ^client, ack} ->
        write("/work/event_ack", Integer.to_string(ack))
        loop(client, ready_count, turn)

      {:runner_disconnected, ^client} ->
        loop(client, ready_count, turn)

      {:runner_error, ^client, error} ->
        raise "Runner error: #{inspect(error)}"
    after
      to_timeout(minute: 3) -> raise "Runner acceptance timed out"
    end
  end

  defp write(path, value) do
    File.write!(path <> ".tmp", value)
    File.rename!(path <> ".tmp", path)
  end
end

Clay.RunnerAcceptance.run()
