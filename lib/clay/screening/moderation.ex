defmodule Clay.Screening.Moderation do
  @moduledoc "OpenAI moderation for text and inline image bytes, without image decoding."
  alias Clay.Screening.HTTP
  @model "omni-moderation-2024-09-26"
  @categories ~w(harassment harassment/threatening hate hate/threatening illicit illicit/violent self-harm self-harm/intent self-harm/instructions sexual sexual/minors violence violence/graphic)

  def model, do: @model
  def categories, do: @categories

  def screen(text, images \\ [], options \\ []) when is_binary(text) and is_list(images) do
    with {:ok, inputs} <- image_inputs(images),
         {:ok, body} <-
           HTTP.post(
             Keyword.get(options, :url, "https://api.openai.com/v1/moderations"),
             options[:api_key],
             %{model: @model, input: [%{type: "text", text: text} | inputs]},
             options
           ) do
      decode(body)
    end
  end

  defp image_inputs(images) do
    if Enum.all?(images, fn
         {mime, bytes}
         when mime in ~w(image/png image/jpeg image/webp image/gif) and is_binary(bytes) ->
           true

         _ ->
           false
       end) do
      {:ok,
       Enum.map(images, fn {mime, bytes} ->
         %{type: "image_url", image_url: %{url: "data:#{mime};base64,#{Base.encode64(bytes)}"}}
       end)}
    else
      {:error, :invalid_image}
    end
  end

  def decode(%{"model" => @model, "id" => id, "results" => [result]}) when is_binary(id) do
    with %{
           "flagged" => flagged,
           "categories" => flags,
           "category_scores" => scores,
           "category_applied_input_types" => types
         } <- result,
         true <- is_boolean(flagged) and is_map(flags) and is_map(scores) and is_map(types),
         true <-
           Enum.all?([flags, scores, types], &(Enum.sort(Map.keys(&1)) == Enum.sort(@categories))),
         true <-
           Enum.all?(@categories, fn key ->
             (is_boolean(flags[key]) or
                (key in ~w(illicit illicit/violent) and is_nil(flags[key]))) and
               is_number(scores[key]) and scores[key] >= 0 and scores[key] <= 1 and
               is_list(types[key]) and Enum.all?(types[key], &(&1 in ~w(text image)))
           end),
         true <- flagged == Enum.any?(flags, fn {_, value} -> value == true end) do
      {:ok,
       %{model: @model, flagged: flagged, categories: flags, scores: scores, input_types: types}}
    else
      _ -> {:error, :invalid_response}
    end
  end

  def decode(_), do: {:error, :invalid_response}
end
