defmodule Clay.Runner.Worker do
  @moduledoc "Owns one worker session's bootstrap credentials in memory."

  use GenServer

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def authenticate(credentials, gateway_url) do
    GenServer.call(__MODULE__, {:authenticate, credentials, gateway_url})
  end

  def credentials! do
    credentials =
      case Process.whereis(__MODULE__) do
        nil -> nil
        _ -> GenServer.call(__MODULE__, :credentials)
      end

    credentials || raise ArgumentError, "Worker bootstrap credentials are required"
  end

  @impl GenServer
  def init(_opts), do: {:ok, nil}

  @impl GenServer
  def handle_call(
        {:authenticate, %{"capability" => capability, "session_id" => id}, url},
        _from,
        nil
      )
      when is_binary(capability) and byte_size(capability) in 1..8192 do
    case Ecto.UUID.cast(id) do
      {:ok, _} -> {:reply, :ok, [gateway_url: url, capability: capability]}
      :error -> {:reply, {:error, :invalid_credentials}, nil}
    end
  end

  def handle_call({:authenticate, _, _}, _from, state),
    do: {:reply, {:error, :worker_already_authenticated}, state}

  def handle_call(:credentials, _from, state), do: {:reply, state, state}

  @impl GenServer
  def format_status(status), do: Map.put(status, :state, :redacted)
end
