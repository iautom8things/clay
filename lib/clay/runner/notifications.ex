defmodule Clay.Runner.Notifications do
  @moduledoc """
  Bridges Postgres wakeups to this role's local PubSub. Consumers replay durable rows.
  A notification's payload is a UUID; it wakes `topic <> payload` (`"runner:"` and a
  session ID by default) with `{:runner_wakeup, channel}`. A session's wakeup also
  goes to `topic/0`, for consumers of every session. Every node of the role listens
  for itself, so a wakeup goes to this node's subscribers only.
  """
  use GenServer

  @sessions "runner:"

  @doc "The topic that gets `{:runner_wakeup, channel, session_id}` for every session."
  def topic, do: "runner"

  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  def child_spec(opts),
    do: %{id: Keyword.get(opts, :name, __MODULE__), start: {__MODULE__, :start_link, [opts]}}

  @impl GenServer
  def init(opts) do
    repo = Keyword.fetch!(opts, :repo)
    config = repo.config()
    config = Keyword.merge(config, Ecto.Repo.Supervisor.parse_url(config[:url] || ""))
    config = Keyword.drop(config, [:name, :pool, :pool_size, :after_connect])
    {:ok, connection} = Postgrex.Notifications.start_link(config ++ [auto_reconnect: true])

    case Postgrex.Notifications.listen(connection, Keyword.fetch!(opts, :channel)) do
      {status, _ref} when status in [:ok, :eventually] ->
        {:ok, {connection, Keyword.get(opts, :topic, @sessions)}}
    end
  end

  @impl GenServer
  def handle_info({:notification, connection, _ref, channel, id}, {connection, prefix} = state) do
    if match?({:ok, _}, Ecto.UUID.cast(id)) do
      Phoenix.PubSub.local_broadcast(Clay.PubSub, prefix <> id, {:runner_wakeup, channel})

      if prefix == @sessions,
        do: Phoenix.PubSub.local_broadcast(Clay.PubSub, topic(), {:runner_wakeup, channel, id})
    end

    {:noreply, state}
  end

  @impl GenServer
  def terminate(_reason, {connection, _topic}), do: GenServer.stop(connection)
end
