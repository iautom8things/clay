defmodule Clay.Turnstile do
  @moduledoc "Server verification for signup, over-quota sign-in, billing and founder forms. Missing configuration fails closed."

  @url "https://challenges.cloudflare.com/turnstile/v0/siteverify"

  def site_key, do: config()[:site_key]

  def available?, do: available?(config())

  def verify(token, opts \\ [])

  def verify(token, opts) when is_binary(token) and byte_size(token) in 1..2048 do
    settings = config()
    {action, opts} = Keyword.pop(opts, :action, "founder_reservation")
    {remote_ip, opts} = Keyword.pop(opts, :remote_ip)
    form = [secret: settings[:secret_key], response: token]

    form =
      if is_tuple(remote_ip), do: form ++ [remoteip: to_string(:inet.ntoa(remote_ip))], else: form

    if available?(settings) do
      request =
        Req.new(
          url: @url,
          form: form,
          receive_timeout: to_timeout(second: 5),
          connect_options: [timeout: to_timeout(second: 5)],
          retry: false
        )
        |> Req.merge(Keyword.merge(settings[:request_options] || [], opts))

      case Req.post(request) do
        {:ok, %{status: 200, body: %{"success" => true} = body}} ->
          action? = body["action"] == action

          test_response? =
            settings[:allow_test_keys] == true and
              settings[:secret_key] == "1x0000000000000000000000000000000AA" and
              (get_in(body, ["metadata", "result_with_testing_key"]) == true or
                 body["action"] == "test")

          hostname? = is_nil(settings[:hostname]) or body["hostname"] == settings[:hostname]

          if (action? or test_response?) and hostname?, do: :ok, else: {:error, :challenge}

        _ ->
          {:error, :challenge}
      end
    else
      {:error, :challenge}
    end
  end

  def verify(_, _), do: {:error, :challenge}

  defp available?(settings) do
    keys? = Enum.all?([settings[:site_key], settings[:secret_key]], &present?/1)

    keys? and
      (settings[:allow_test_keys] == true or
         (present?(settings[:hostname]) and
            not Enum.any?([settings[:site_key], settings[:secret_key]], fn key ->
              String.starts_with?(key, ["1x", "2x", "3x"])
            end)))
  end

  defp present?(value), do: is_binary(value) and String.trim(value) != ""

  defp config, do: Application.get_env(:clay, __MODULE__, [])
end
