defmodule Clay.Studio.ReelWriter do
  @moduledoc """
  Owns Local reel writes, so `Clay.Studio.Cues` never waits on disk or on the
  node-wide retention lock. One mailbox keeps cues in admission order.

  It also owns the table where `Clay.Studio.ReelRetention` remembers each
  workspace's last sweep, which spaces the sweeps out.
  """
  use GenServer
  alias Clay.Studio.{Reel, ReelRetention}

  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  def record(project, cue, opts \\ [], server \\ __MODULE__),
    do: GenServer.cast(server, {:record, project, cue, opts})

  @doc "Waits until every cue queued before this call is on disk."
  def sync(server \\ __MODULE__, timeout \\ 5_000) do
    GenServer.call(server, :sync, timeout)
  catch
    :exit, _ -> {:error, :unavailable}
  end

  @doc """
  Waits until the cues already sent to `Clay.Studio.Cues` are on disk. Call it
  before deleting a project's folder, or a late cue writes into it.
  """
  def settle(timeout \\ to_timeout(second: 30)) do
    _ = :sys.get_state(Clay.Studio.Cues, timeout)
    sync(__MODULE__, timeout)
  catch
    :exit, _ -> {:error, :unavailable}
  end

  @impl true
  def init(_opts) do
    :ok = ReelRetention.track_sweeps()
    {:ok, nil}
  end

  @impl true
  def handle_call(:sync, _from, state), do: {:reply, :ok, state}

  @impl true
  def handle_cast({:record, project, cue, opts}, state) do
    Reel.record(project, cue, opts)
    {:noreply, state}
  end
end
