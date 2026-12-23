defmodule Clay.TemplateRouter.Jev do
  @moduledoc "Jev 1.13 decisions through OpenRouter. No request or response logging."

  @model "typesafe/jev-1.13"
  @served_models [@model, "typesafe/jev-1.13-20260917", "jev-1.13.0"]
  @url "https://openrouter.ai/api/alpha/decisions"

  @doc "The default deadline for the whole request, in milliseconds."
  def default_timeout, do: to_timeout(second: 10)

  @doc """
  Asks Jev each of `questions` (`%{key => question}`, yes-or-no `noul`
  questions) about `text`, which goes only in the request state. Returns
  `{:ok, %{scores: %{key => 0..1}, model: model}}` with exactly those keys.
  """
  def decide(text, questions, options \\ []) when is_binary(text) and is_map(questions) do
    body = %{model: @model, state: %{message: text}, questions: questions}

    with {:ok, body} <- post(options[:api_key], body, options),
         {:ok, scores, model} <- decode(body, Map.keys(questions)) do
      {:ok, %{scores: scores, model: model}}
    end
  end

  def decode(%{"model" => model, "answers" => answers}, keys)
      when model in @served_models and is_map(answers) do
    if Enum.sort(Map.keys(answers)) == Enum.sort(keys) and
         Enum.all?(answers, fn
           {_, %{"type" => "noul", "noul" => score} = answer} ->
             map_size(answer) == 2 and is_number(score) and score >= 0 and score <= 1

           _ ->
             false
         end) do
      {:ok, Map.new(answers, fn {key, answer} -> {key, answer["noul"]} end), model}
    else
      {:error, :invalid_response}
    end
  end

  def decode(_, _), do: {:error, :invalid_response}

  # `:timeout` covers the pool, the connection and the response together.
  defp post(key, body, options) when is_binary(key) and key != "" do
    timeout = Keyword.get(options, :timeout, default_timeout())

    request =
      Req.new(
        url: Keyword.get(options, :url, @url),
        auth: {:bearer, key},
        json: body,
        receive_timeout: timeout,
        finch: [pool_timeout: timeout, conn_opts: [transport_opts: [timeout: timeout]]],
        retry: false,
        redirect: false
      )

    request = if plug = options[:plug], do: Req.merge(request, plug: plug), else: request
    task = Task.async(fn -> perform(request) end)

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      _ -> {:error, :unavailable}
    end
  end

  defp post(_, _, _), do: {:error, :not_configured}

  defp perform(request) do
    case Req.post(request) do
      {:ok, %Req.Response{status: 200, body: body}} when is_map(body) -> {:ok, body}
      {:ok, %Req.Response{status: status}} -> {:error, {:http, status}}
      {:error, _} -> {:error, :unavailable}
    end
  rescue
    _ -> {:error, :unavailable}
  end
end
