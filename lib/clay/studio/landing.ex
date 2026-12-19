defmodule Clay.Studio.Landing do
  @moduledoc "Person-initiated draft landing and discard, without starting an agent turn."

  alias Clay.{Assembly, Authz, Hosted, Project, Projects}
  alias Clay.Workpad.Drafts
  alias Clay.Workpad.Drafts.Copy

  def preview(actor, project, feed, ids) do
    with :ok <- authorize(actor, project),
         {:ok, id} <- draft_id(feed),
         {:ok, preview} <- Copy.preview_take(project, id, ids) do
      {:ok, Map.put(preview, :project_id, project.id)}
    end
  end

  def take(actor, project, %{project_id: project_id} = preview) do
    with :ok <- authorize(actor, project),
         true <- project.id == project_id,
         {:ok, report} <-
           Copy.copy(project, preview.from, "main", preview.ids,
             replace: true,
             preview: preview.token,
             person: true
           ) do
      record_notice(
        project,
        "The person took #{Enum.join(report.copied, ", ")} from draft #{preview.from} into Main. The copy baselines are current. They can Undo this landing."
      )

      # Finish adoption before returning an Undo target or switching the visible feed.
      # Otherwise the page can request a Main mesh that Undo has already removed.
      Assembly.render(project, views: false)
      {:ok, report}
    else
      false -> {:error, "That Take belongs to another project."}
      error -> error
    end
  end

  def take(_actor, _project, _preview), do: {:error, "Preview the draft parts first."}

  def discard(actor, project, feed) do
    with :ok <- authorize(actor, project),
         {:ok, id} <- draft_id(feed),
         :ok <- Drafts.discard(project, id) do
      record_notice(
        project,
        "The person discarded draft #{id}. Its work is gone; retained chat and replay are unchanged."
      )

      :ok
    end
  end

  defp authorize(actor, project) do
    cond do
      Hosted.enabled?() -> {:error, "Draft actions are available in Clay Local."}
      Authz.authorize(actor, :write, project) != :ok -> {:error, "This project is not yours."}
      true -> :ok
    end
  end

  defp draft_id("draft:" <> id), do: {:ok, id}
  defp draft_id(_), do: {:error, "Choose an owned draft first."}

  # The next Local tool result consumes notices once. This never contacts Agent.
  def deliver(result, project) do
    notices = notices(project, fn pending -> {pending, []} end)

    if notices == [] do
      result
    else
      text = "[Clay: " <> Enum.join(notices, " ") <> "]\n"

      Map.update!(result, :content, fn content ->
        [%{type: "text", text: text} | content]
      end)
    end
  end

  defp record_notice(project, text),
    do: notices(project, fn pending -> {:ok, Enum.take(pending ++ [text], -20)} end)

  defp notices(project, fun) do
    :global.trans({{__MODULE__, project.dir}, self()}, fn ->
      {:ok, file} = Projects.safe_path(project, ".clay/landing-notices.json")

      pending =
        with {:ok, bytes} <- File.read(file),
             {:ok, list} when is_list(list) <- Jason.decode(bytes),
             do: list,
             else: (_ -> [])

      {result, updated} = fun.(pending)

      if pending != updated do
        File.mkdir_p!(Project.clay_dir(project))
        tmp = file <> ".#{System.unique_integer([:positive])}.tmp"
        File.write!(tmp, Jason.encode!(updated))
        File.rename!(tmp, file)
      end

      result
    end)
  end
end
