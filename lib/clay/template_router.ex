defmodule Clay.TemplateRouter do
  @moduledoc """
  Deterministic first, agent second. Before
  a project's first agent turn, Jev answers "can this template make it?" once
  per template (`priv/templates/index.json`), about a fraction of a cent for
  all of them. A template that clears the threshold is offered in the chat
  instead of starting the agent; anything else, an outage included, goes to
  the agent as before.

  Configured with `config :clay, :template_router, enabled: true, threshold: 0.8`.
  Jev's endpoint and key are the screening ones (`config :clay, :screening, jev: ...`).
  """

  alias Clay.{Chat, History, Project, Templates}
  alias Clay.Screening.Jev

  @default_threshold 0.8

  def enabled?, do: config()[:enabled] == true

  @doc """
  Whether a message should be routed: the router is on, the message has no
  pictures, it is the project's first (`first_message?/1`) and there is no
  design yet (no saved revision, so nothing made with Add, a plugin or a
  scan). Afterwards, a fresh agent conversation included, every message goes
  to the agent. Never on hosted: the offer ends in Add's template, which
  hosted control can't make, and the agent has `templates` and `new_part`.
  """
  def route?(%Project{} = project, images) do
    is_nil(project.parent_id) and enabled?() and not Clay.Hosted.enabled?() and images == [] and
      project.agent_sessions == %{} and
      first_message?(Chat.history(project)) and History.list(project) == []
  end

  @doc """
  Whether `history`, which already holds the message being sent, is the
  start of the project's chat: one message, no reply, no tool call and no
  template offered yet.
  """
  def first_message?(history) do
    Enum.count(history, &(&1["kind"] == "user")) <= 1 and
      not Enum.any?(history, &(&1["kind"] in ~w(assistant tool template)))
  end

  @doc """
  Whether a template offer can still be declined: nothing was said after it.
  """
  def open_offer?(history, offer_id) do
    case Enum.drop_while(history, &(&1["id"] != offer_id)) do
      [%{"kind" => "template"} | after_offer] ->
        not Enum.any?(after_offer, &(&1["kind"] in ~w(user assistant tool)))

      _ ->
        false
    end
  end

  @doc """
  Records what the person did with an offer of `template`: `:used` (opened
  it) or `:declined` (asked Claude instead). Never carries the message text.
  """
  def answered(answer, template) when answer in [:used, :declined] do
    :telemetry.execute([:clay, :template_router, :answer], %{count: 1}, %{
      answer: answer,
      template: template
    })
  end

  @doc """
  The template that can make what `text` asks for, as `{:template, entry, score}`
  with its index entry, or `:agent`.
  """
  def route(text, options \\ []) when is_binary(text) do
    templates = Keyword.get_lazy(options, :templates, &Templates.list/0)

    jev =
      Keyword.get_lazy(options, :jev, fn ->
        Application.get_env(:clay, :screening, [])[:jev] || []
      end)

    threshold = Keyword.get(options, :threshold, config()[:threshold] || @default_threshold)
    started = System.monotonic_time()

    result =
      case questions(templates) do
        questions when map_size(questions) == 0 -> {:error, :no_templates}
        questions -> Jev.decide(text, questions, jev)
      end

    outcome = pick(result, templates, threshold)
    measure(outcome, result, started)
    outcome
  end

  @doc "One yes-or-no question per template, keyed by its name."
  def questions(templates) do
    for %{"name" => name, "title" => title, "description" => description} <- templates,
        is_binary(name),
        into: %{} do
      {name,
       %{
         type: "noul",
         instructions:
           "Can Clay's #{title} template make the part this message asks for, by changing only " <>
             "its sizes and options and the tools it holds? The template: #{description} " <>
             "Answer no when the message asks for a different kind of part, extra features, " <>
             "changes to an existing design, or anything that is not a part.",
         criteria: %{"true" => "Yes", "false" => "No"}
       }}
    end
  end

  defp pick({:ok, %{scores: scores}}, templates, threshold) do
    {name, score} = Enum.max_by(scores, &elem(&1, 1))

    case Enum.find(templates, &(&1["name"] == name)) do
      %{} = entry when score >= threshold -> {:template, entry, score}
      _ -> :agent
    end
  end

  defp pick(_error, _templates, _threshold), do: :agent

  defp measure(outcome, result, started) do
    {kind, template, score} =
      case {outcome, result} do
        {{:template, entry, score}, _} -> {:template, entry["name"], score}
        {:agent, {:ok, %{scores: scores}}} -> {:agent, nil, scores |> Map.values() |> Enum.max()}
        {:agent, {:error, _}} -> {:error, nil, nil}
      end

    :telemetry.execute(
      [:clay, :template_router, :route],
      %{duration: System.monotonic_time() - started, score: score},
      %{outcome: kind, template: template}
    )
  end

  defp config, do: Application.get_env(:clay, :template_router, [])
end
