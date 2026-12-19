defmodule Clay.Billing.Stripe do
  @moduledoc "Stripe test-mode HTTP boundary. Only loopback servers and test keys are accepted."

  def config, do: Application.fetch_env!(:clay, :stripe)

  def request(method, path, form \\ [], idempotency_key \\ nil) do
    opts = config()
    url = URI.parse(opts[:base_url])
    key = opts[:secret_key]

    if url.host in ["localhost", "127.0.0.1", "::1"] and url.scheme in ["http", "https"] and
         is_binary(key) and String.starts_with?(key, "sk_test_") do
      headers = [{"stripe-version", opts[:api_version]}]

      headers =
        if idempotency_key, do: [{"idempotency-key", idempotency_key} | headers], else: headers

      request_opts = [
        method: method,
        url: opts[:base_url] <> path,
        auth: {:bearer, key},
        headers: headers,
        retry: false,
        redirect: false,
        receive_timeout: to_timeout(second: 10)
      ]

      request_opts =
        if method == :post, do: Keyword.put(request_opts, :form, form), else: request_opts

      case Req.request(Keyword.merge(request_opts, Keyword.take(opts, [:plug]))) do
        {:ok, %Req.Response{status: status, body: %{"livemode" => true}}}
        when status in 200..299 ->
          {:error, :live_mode_forbidden}

        {:ok, %Req.Response{status: status, body: body}}
        when status in 200..299 and is_map(body) ->
          {:ok, body}

        _ ->
          {:error, :stripe_unavailable}
      end
    else
      {:error, :test_mode_required}
    end
  end
end
