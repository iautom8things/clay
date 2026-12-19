defmodule ClayWeb.BrowserActivity do
  @moduledoc """
  When someone last used Clay in a browser: a page that connected, navigated
  or sent an event. Disconnected renders don't count, so `bin/clay`'s own
  readiness probe leaves it alone, and agents never touch it because their
  MCP calls reach no LiveView. An open tab nobody touches sends no events.

  `ClayWeb.Plugs.Activity` reports it to `bin/clay update`, which waits
  while it is recent so a restart doesn't land under the person using Clay.
  """

  @events [
    [:phoenix, :live_view, :mount, :start],
    [:phoenix, :live_view, :handle_params, :start],
    [:phoenix, :live_view, :handle_event, :start],
    [:phoenix, :live_component, :handle_event, :start]
  ]

  @doc "Starts recording. The application calls it once at boot."
  @spec attach() :: :ok
  def attach do
    ref = :atomics.new(1, signed: true)
    :persistent_term.put(__MODULE__, ref)
    :telemetry.detach(__MODULE__)
    attach(__MODULE__, ref)
  end

  @doc false
  def attach(id, ref) do
    :ok = :telemetry.attach_many(id, @events, &__MODULE__.handle_event/4, ref)
  end

  @doc false
  def handle_event(_event, _measurements, %{socket: socket}, ref) do
    if Phoenix.LiveView.connected?(socket),
      do: :atomics.put(ref, 1, System.system_time(:second))

    :ok
  end

  def handle_event(_event, _measurements, _metadata, _ref), do: :ok

  @doc "Seconds since a browser was last active, or nil when none has been since boot."
  @spec idle_seconds(:atomics.atomics_ref() | nil) :: non_neg_integer() | nil
  def idle_seconds(ref \\ :persistent_term.get(__MODULE__, nil))
  def idle_seconds(nil), do: nil

  def idle_seconds(ref) do
    case :atomics.get(ref, 1) do
      0 -> nil
      at -> max(System.system_time(:second) - at, 0)
    end
  end
end
