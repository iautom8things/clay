defmodule Clay.Screening.Jev do
  @moduledoc "Jev 1.13 decisions through OpenRouter. No request or response logging."
  alias Clay.Screening.{Categories, HTTP}

  @model "typesafe/jev-1.13"
  @served_models [@model, "typesafe/jev-1.13-20260917", "jev-1.13.0"]
  def model, do: @model

  def screen(text, options \\ []) when is_binary(text),
    do: decide(text, Categories.questions(), options)

  @doc """
  Asks Jev each of `questions` (`%{key => question}`, yes-or-no `noul`
  questions) about `text`, which goes only in the request state. Returns
  `{:ok, %{scores: %{key => 0..1}, model: model}}` with exactly those keys.
  """
  def decide(text, questions, options \\ []) when is_binary(text) and is_map(questions) do
    with {:ok, body} <-
           HTTP.post(
             Keyword.get(options, :url, "https://openrouter.ai/api/alpha/decisions"),
             options[:api_key],
             %{model: @model, state: %{message: text}, questions: questions},
             options
           ),
         {:ok, scores, model} <- decode(body, Map.keys(questions)) do
      {:ok, %{scores: scores, model: model}}
    end
  end

  def decode(body, keys \\ Categories.keys())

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
end
