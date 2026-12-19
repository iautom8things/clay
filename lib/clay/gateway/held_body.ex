defmodule Clay.Gateway.HeldBody do
  @moduledoc """
  Keeps a submitted request body until upstream has sent it and screening is
  done with it, so neither the stream's owner nor its upstream keeps a copy
  while the response streams. Screening takes the decoded body; upstream opens
  the provider's JSON and pulls it one piece at a time. The holder exits once
  upstream has pulled the last piece (or exited) and screening has exited, and
  the TLS connections that carried the body have had time to hibernate
  (`Clay.Outbound`), or once the stream's owner exits. The stream manager
  releases the body's share of the budget when it does.

  Holders stay out of the stream supervisor: a TPM budget restart waits for
  that supervisor's children, and a queued request's holder exits only after
  its grant. Each lives no longer than the process that started it or, once
  `watch/2` names one, the stream's owner.
  """
  use GenServer

  # OTP's TLS processes keep their last records until they hibernate,
  # `Clay.Outbound.hibernate_after/0` after their last write. The holder lingers
  # that long and this much more.
  @linger_margin to_timeout(millisecond: 100)

  @doc "Starts a holder for `body` that exits with the caller until `watch/2`."
  def start(body) do
    {:ok, holder} = GenServer.start(__MODULE__, {body, self()})
    holder
  end

  @doc "Exits once `owner`, the stream's owner, exits."
  def watch(holder, owner), do: GenServer.cast(holder, {:watch, owner})

  @doc "Screening's copy of the decoded body. The holder waits for the caller to exit."
  def take(holder), do: call(holder, :take)

  @doc """
  Encodes the body with the provider's `extra` fields for upstream and returns
  its length. Upstream then pulls it with `next/1`.
  """
  def open(holder, extra), do: call(holder, {:open, extra})

  @doc "The next piece of the opened JSON, or `:eof` once upstream has pulled them all."
  def next(holder), do: GenServer.call(holder, :next)

  defp call(holder, request) do
    GenServer.call(holder, request)
  catch
    :exit, _ -> {:error, :body_unavailable}
  end

  @impl GenServer
  def init({body, starter}) do
    {:ok,
     %{body: body, pieces: nil, screening: nil, upstream: nil, owner: Process.monitor(starter)}}
  end

  @impl GenServer
  def handle_call(:take, {pid, _}, %{screening: nil} = state),
    do: {:reply, {:ok, state.body}, %{state | screening: Process.monitor(pid)}}

  # Iodata references the decoded strings instead of copying them, as Req's own
  # JSON encoding does.
  def handle_call({:open, extra}, {pid, _}, %{upstream: nil} = state) do
    pieces =
      state.body
      |> Map.merge(extra)
      |> Jason.encode_to_iodata!()
      |> :erlang.iolist_to_iovec()

    {:reply, {:ok, IO.iodata_length(pieces)},
     %{state | pieces: pieces, upstream: Process.monitor(pid)}}
  end

  def handle_call(:next, _from, %{pieces: [piece | rest]} = state),
    do: {:reply, {:ok, piece}, %{state | pieces: rest}}

  def handle_call(:next, _from, %{pieces: []} = state) do
    Process.demonitor(state.upstream, [:flush])
    {:reply, :eof, done(%{state | pieces: nil, upstream: :done})}
  end

  def handle_call(_request, _from, state), do: {:reply, {:error, :body_unavailable}, state}

  @impl GenServer
  def handle_cast({:watch, owner}, state) do
    Process.demonitor(state.owner, [:flush])
    {:noreply, %{state | owner: Process.monitor(owner)}}
  end

  @impl GenServer
  def handle_info({:DOWN, ref, :process, _, _}, %{owner: ref} = state),
    do: {:stop, :normal, state}

  def handle_info({:DOWN, ref, :process, _, _}, %{screening: ref} = state),
    do: {:noreply, done(%{state | screening: :done})}

  def handle_info({:DOWN, ref, :process, _, _}, %{upstream: ref} = state),
    do: {:noreply, done(%{state | pieces: nil, upstream: :done})}

  def handle_info(:release, state), do: {:stop, :normal, state}

  def handle_info(_message, state), do: {:noreply, state}

  defp done(%{screening: :done, upstream: :done} = state) do
    Process.send_after(self(), :release, Clay.Outbound.hibernate_after() + @linger_margin)
    state
  end

  defp done(state), do: state
end
