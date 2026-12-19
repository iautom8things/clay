defmodule Clay.Gateway.Upstream do
  @moduledoc "Drains provider SSE independently of the HTTP consumer, with bounded delivery."

  alias Clay.Gateway.{Events, HeldBody, Tokens}

  @doc """
  Sends the body `holder` keeps (`Clay.Gateway.HeldBody`) with the provider's
  fields and delivers the response to `client`. `answered` runs once the
  response's terminal event is in, before `client` gets the bytes that end it.
  """
  def run(holder, provider, client, owner, answered) do
    case HeldBody.open(holder, provider.body) do
      {:ok, length} -> post(holder, length, provider, client, owner, answered)
      {:error, _} -> {:error, :upstream_unknown}
    end
  end

  defp post(holder, length, provider, client, owner, answered) do
    monitor = Process.monitor(client)

    initial = %{
      events: Events.new(),
      rejection: "",
      client: client,
      monitor: monitor,
      headers?: false,
      provider_sent?: false,
      answered: answered
    }

    result =
      Req.post(provider.url,
        headers:
          [
            {"content-type", "application/json"},
            {"accept", "application/json"},
            {"content-length", Integer.to_string(length)}
          ] ++ provider.headers,
        body: pieces(holder),
        retry: false,
        redirect: false,
        decode_body: false,
        connect_options: [transport_opts: Clay.Outbound.transport_opts(provider.url)],
        receive_timeout: to_timeout(minute: 9),
        into: fn {:data, bytes}, {request, response} ->
          state = Map.get(response.private, :gateway, initial)

          if not state.provider_sent? do
            send(
              owner,
              {:gateway_provider, self(),
               List.first(Req.Response.get_header(response, provider.request_id_header))}
            )
          end

          state =
            if response.status == 200 do
              events = Events.push(state.events, bytes)
              if is_nil(state.events.terminal) and events.terminal, do: state.answered.()
              %{state | events: events}
            else
              rejection = if state.rejection, do: state.rejection <> bytes, else: nil

              %{
                state
                | rejection:
                    if(is_binary(rejection) and byte_size(rejection) <= 65_536,
                      do: rejection,
                      else: nil
                    )
              }
            end

          state = deliver(%{state | provider_sent?: true}, response.status, bytes)

          {:cont, {request, %{response | private: Map.put(response.private, :gateway, state)}}}
        end
      )

    Process.demonitor(monitor, [:flush])
    outcome(result, provider)
  end

  # Req's request keeps only this stream, so once the last piece is sent this
  # process holds none of the body.
  defp pieces(holder) do
    Stream.resource(
      fn -> holder end,
      fn holder ->
        case HeldBody.next(holder) do
          {:ok, piece} -> {[piece], holder}
          :eof -> {:halt, holder}
        end
      end,
      fn _holder -> :erlang.garbage_collect() end
    )
  end

  defp deliver(%{client: nil} = state, _, _), do: state

  defp deliver(state, status, bytes) do
    if not state.headers?, do: send(state.client, {:gateway_headers, status})
    ref = make_ref()
    send(state.client, {:gateway_chunk, self(), ref, bytes})

    receive do
      {:gateway_ack, ^ref} -> %{state | headers?: true}
      {:DOWN, monitor, :process, _, _} when monitor == state.monitor -> %{state | client: nil}
    after
      to_timeout(second: 1) -> %{state | client: nil}
    end
  end

  defp outcome({:ok, response}, provider) do
    request_id = List.first(Req.Response.get_header(response, provider.request_id_header))
    state = Map.get(response.private, :gateway, %{events: Events.new()})

    if rejection?(provider.kind, response.status, Map.get(state, :rejection)) do
      {:ok, %{credits: Decimal.new(0), provider_request_id: request_id}}
    else
      terminal_outcome(state.events, request_id, provider)
    end
  end

  defp outcome(_, _), do: {:error, :upstream_unknown}

  defp rejection?(kind, status, bytes)
       when status in [400, 401, 402, 403, 429] and is_binary(bytes) do
    case Clay.Gateway.Body.decode(bytes) do
      {:ok, %{"error" => error} = body} when is_map(error) and map_size(body) == 1 ->
        admission_error?(kind, status, error)

      _ ->
        false
    end
  end

  defp rejection?(_, _, _), do: false

  defp admission_error?(:openrouter, status, %{"code" => code, "message" => message} = error)
       when is_integer(code) and code == status and is_binary(message) and message != "" do
    is_nil(error["metadata"]) or is_map(error["metadata"])
  end

  defp admission_error?(:openrouter, _, _), do: false

  defp admission_error?(kind, status, error) when kind in [:openai, :azure],
    do: admission_error?(status, error)

  defp admission_error?(400, error), do: error["type"] == "invalid_request_error"

  defp admission_error?(401, error),
    do: error["type"] in ~w(authentication_error invalid_request_error)

  defp admission_error?(403, error),
    do: error["type"] in ~w(permission_error invalid_request_error)

  defp admission_error?(429, error),
    do:
      error["type"] in ~w(rate_limit_exceeded rate_limit_error insufficient_quota) or
        error["code"] in ~w(rate_limit_exceeded insufficient_quota slow_down credit_balance_exhausted organization_spend_limit_exceeded project_spend_limit_exceeded organization_usage_limit_exceeded)

  defp admission_error?(_, _), do: false

  defp terminal_outcome(events, provider, route) do
    case events do
      %{invalid?: false, terminal: %{"id" => id, "usage" => usage}} ->
        with {:ok, credits} <- usage_cost(usage) do
          credits = if route[:billing] == :byo, do: Decimal.new(0), else: credits
          {:ok, %{credits: credits, provider_request_id: provider || id, usage: usage}}
        else
          _ -> {:error, %{provider_request_id: provider || id}}
        end

      _ ->
        {:error, %{provider_request_id: provider}}
    end
  end

  defp usage_cost(%{"input_tokens" => input, "output_tokens" => output} = usage)
       when is_integer(input) and input >= 0 and is_integer(output) and output >= 0 do
    details = Map.get(usage, "input_tokens_details") || %{}
    cached = if is_map(details), do: Map.get(details, "cached_tokens", 0), else: :invalid
    writes = if is_map(details), do: Map.get(details, "cache_write_tokens", 0), else: :invalid

    if is_integer(cached) and cached >= 0 and is_integer(writes) and writes >= 0 and
         cached + writes <= input,
       do: {:ok, Tokens.usage_credits(input, output, cached, writes)},
       else: {:error, :invalid_usage}
  end

  defp usage_cost(_), do: {:error, :invalid_usage}
end
