defmodule Clay.RunnerControlAcceptance do
  def run do
    {:ok, _} = Application.ensure_all_started(:clay)
    if File.exists?("/work/watch"), do: Clay.Runner.subscribe(File.read!("/work/watch"))
    loop()
  end

  defp loop do
    case File.read("/work/request.json") do
      {:ok, json} ->
        request = Jason.decode!(json)

        previous =
          if File.exists?("/work/reply.json"),
            do: Jason.decode!(File.read!("/work/reply.json"))["id"]

        if previous != request["id"] do
          result = execute(request)
          write("/work/reply.json", %{"id" => request["id"], "result" => result})
        end

      {:error, :enoent} ->
        :ok
    end

    if File.exists?("/work/watch") do
      {:ok, events} = Clay.Runner.events(File.read!("/work/watch"))
      write("/work/observed.json", events)
    end

    receive do
      {:runner_wakeup, "worker_events"} -> loop()
    after
      to_timeout(millisecond: 100) -> loop()
    end
  end

  defp execute(%{"op" => "create", "attrs" => attrs}) do
    {:ok, lease, 0} = DateTime.from_iso8601(attrs["lease_expires_at"])
    {:ok, session} = Clay.Sessions.create(Map.put(attrs, "lease_expires_at", lease))
    {:ok, environment} = Clay.Sessions.Bootstrap.environment(session.id)
    File.write!("/work/watch", session.id)
    Clay.Runner.subscribe(session.id)
    %{"session_id" => session.id, "environment" => Map.new(environment)}
  end

  defp execute(%{"op" => "command", "session_id" => id, "kind" => kind, "payload" => payload}) do
    {:ok, seq} = Clay.Runner.command(id, kind, payload)
    seq
  end

  defp execute(%{"op" => "events", "session_id" => id}) do
    {:ok, events} = Clay.Runner.events(id)
    events
  end

  defp write(path, data) do
    File.write!(path <> ".tmp", Jason.encode!(data))
    File.rename!(path <> ".tmp", path)
  end
end

Clay.RunnerControlAcceptance.run()
