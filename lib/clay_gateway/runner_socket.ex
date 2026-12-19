defmodule ClayGateway.RunnerSocket do
  use Phoenix.Socket
  defoverridable handle_in: 2, terminate: 2

  channel "runner:*", ClayGateway.RunnerChannel

  @impl Phoenix.Socket
  def connect(%{"capability" => token}, socket, %{peer_data: %{address: peer}}) do
    with true <- Clay.Gateway.Streams.accepting?(),
         {:ok, claims} <- Clay.Gateway.RunnerAuth.claims(token, peer),
         :ok <- Clay.Gateway.Limits.check(claims["session_id"], :connect),
         {:ok, state} <- Clay.Gateway.RunnerAuth.session(claims) do
      {:ok, socket |> assign(:token, token) |> assign(:peer, peer) |> assign(:session, state)}
    else
      false ->
        Clay.Observability.rejection(:draining)
        :error

      {:error, reason} ->
        Clay.Observability.rejection(reason)
        :error
    end
  end

  def connect(_, _, _) do
    Clay.Observability.rejection(:unauthorized)
    :error
  end

  @impl Phoenix.Socket.Transport
  def handle_in({bytes, _metadata} = message, {_state, socket} = transport) do
    with :ok <- Clay.Gateway.Limits.message(bytes),
         :ok <- Clay.Gateway.Limits.check(socket.assigns.session["session_id"], :frame) do
      result = super(message, transport)
      record_framework_refusal(result, socket)
      result
    else
      {:error, :frame_too_large} ->
        Clay.Observability.rejection(:frame_too_large)
        {:stop, :normal, 1009, transport}

      {:error, :rate_limited} ->
        Clay.Observability.rejection(:rate_limited)
        {:stop, :normal, 1008, transport}
    end
  rescue
    exception ->
      Clay.Observability.rejection(:protocol_error)
      reraise exception, __STACKTRACE__
  end

  @impl Phoenix.Socket.Transport
  def terminate({:error, reason} = error, transport) do
    case reason do
      reason
      when reason in [
             :max_frame_size_exceeded,
             "Received oversize fragmented message",
             "Received compressed frame inflating too much"
           ] ->
        Clay.Observability.rejection(:frame_too_large)

      reason
      when is_binary(reason) or reason in [:client_frame_without_mask, :deserialization_failed] ->
        Clay.Observability.rejection(:protocol_error)

      _ ->
        :ok
    end

    super(error, transport)
  end

  def terminate(reason, transport), do: super(reason, transport)

  defp record_framework_refusal({:reply, :error, {opcode, payload}, _}, socket) do
    reply = socket.serializer.decode!(IO.iodata_to_binary(payload), opcode: opcode)
    reason = get_in(reply.payload, ["response", "reason"])

    if reason not in ~w(draining invalid_join invalid_resume),
      do: Clay.Observability.rejection(:other)
  end

  defp record_framework_refusal(_, _), do: :ok

  @impl Phoenix.Socket
  def id(socket), do: "runner:" <> socket.assigns.session["session_id"]
end
