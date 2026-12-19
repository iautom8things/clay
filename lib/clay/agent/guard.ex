defmodule Clay.Agent.Guard do
  @moduledoc """
  Turn-end Main assembly advice, shared by Agent and eval. The check runs in
  the caller's task and records durable job progress. It never starts an agent
  turn or changes the design. Findings remain advice, including errors.
  """

  alias Clay.{Chat, Jobs, Mechanics, Project, Repo, Scene}

  @doc "Registers the advisory task before it starts, so Stop can interrupt its progress."
  def begin_job(project) do
    with {:ok, scene} <- Scene.read(project), true <- Mechanics.applies?(scene) do
      job = Repo.insert!(%Jobs.Record{project_id: Project.key(project), kind: "assembly check"})

      Jobs.update(job.id,
        stage: "Checking assembly",
        message: "Advice only. Export remains available."
      )

      job.id
    else
      _ -> nil
    end
  end

  @doc "Checks Main and publishes advice without opening another CLI turn."
  def run(project, check \\ &Mechanics.check/1, job \\ nil) do
    job = job || begin_job(project)

    if job do
      try do
        case current(project, check) do
          {:ok, %{} = report} ->
            Chat.broadcast(Project.key(project), {:mechanics, report})

            Jobs.update(job,
              status: :done,
              stage: "done",
              fraction: 1.0,
              message: "Assembly advice: #{report["summary"] || "Check complete."}"
            )

            :ok

          {:error, message} ->
            Jobs.update(job, status: :error, stage: "failed", message: to_string(message))
            :ok
        end
      rescue
        _ ->
          Jobs.update(job,
            status: :error,
            stage: "failed",
            message: "Assembly check failed. Try again from Checks."
          )

          :ok
      end
    else
      :ok
    end
  end

  def interrupt(nil), do: :ok
  def interrupt(job), do: Jobs.interrupt(job)

  @doc "Whether the last mechanics report is missing or stale."
  def due?(nil), do: true
  def due?(%{"stale" => stale}), do: stale == true
  def due?(_report), do: true

  defp current(project, check) do
    report = Mechanics.report(project)
    if due?(report), do: check.(project), else: {:ok, report}
  end

  @doc """
  Whether an `ask_user` question (`"text"`, `"options"`) put `issue` to the
  user: it names one of the issue's objects by id or by a word of four
  letters or more of its name, or for `gravity_only` says "gravity".
  """
  @spec mentioned?(map(), Scene.t(), [map()]) :: boolean()
  def mentioned?(issue, %Scene{} = scene, questions) do
    asked = questions |> Enum.map_join("\n", &question_text/1) |> String.downcase()
    words = for id <- issue["objects"] || [], word <- object_words(scene, id), do: word
    words = if issue["code"] == "gravity_only", do: ["gravity" | words], else: words
    asked != "" and Enum.any?(words, &String.contains?(asked, &1))
  end

  defp object_words(scene, id) do
    name =
      case Scene.get(scene, id) do
        %{name: name} when is_binary(name) -> name
        _ -> ""
      end

    name_words =
      name
      |> String.downcase()
      |> String.split(~r/[^\p{L}\p{N}]+/u, trim: true)
      |> Enum.filter(&(String.length(&1) >= 4))

    Enum.uniq([String.downcase(id), String.replace(String.downcase(id), "_", " ") | name_words])
  end

  defp question_text(q) do
    options =
      for o <- q["options"] || [] do
        if is_map(o), do: "#{o["label"]} #{o["detail"]}", else: to_string(o)
      end

    Enum.join([q["text"] || "" | options], "\n")
  end
end
