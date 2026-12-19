defmodule Clay.Agent.Namer do
  @moduledoc """
  Names a project after what it makes. A project made from the make bar is
  titled with the first words of its request (`Clay.Projects.draft_title/1`),
  such as "I want to print something for", or "New project", and marked
  `auto_title: true`. When its agent starts or ends a turn, or its page
  opens, the small model beside the agent (`Clay.Agent.SmallModel`) reads
  the request, and the agent's replies once there are some, and names the
  project, such as "Halloween critters". A request that doesn't say what it
  makes ("Here are some photos.") waits for the reply. The page's header,
  the projects grid and the export files take the name
  (`Clay.Project.stem/1`). The folder follows once the project is quiet
  (`move_folder/1`); the main `.scad` file keeps its name.

  A project from before the mark is named when its title is the first
  words of its first request, or "New project", with or without the number
  Clay adds to tell two apart; otherwise it is marked `auto_title: false`,
  once. A title the namer gave, or one the person chose, stays.

  Configured with `config :clay, :namer, enabled: true`. Hosted turns run
  on the worker and keep their draft titles.
  """

  require Logger

  alias Clay.{Chat, Project, Projects}
  alias Clay.Agent.SmallModel

  @system """
  You name design projects in Clay, an app that designs things to 3D print or laser cut.
  Reply with the project's name alone: at most 5 words, in sentence case, naming what is being made, like "Flexi bat", "Halloween critters" or "Hook for a 19 mm board".
  Name the thing, never the wish or the files: no "I want", "Make", "Help", "Photos", "Project" or "Design".
  If the messages don't say yet what is being made, reply SKIP.
  No quotes, no full stop, no emoji.
  Write in the language the person wrote in.
  """

  def enabled?, do: config(:enabled, true) and not Clay.Hosted.enabled?()

  @doc """
  Names `project` in the background if its title is Clay's draft, from its
  first request and `request`, the one its turn answers (nil when its page
  opens). Never holds up the caller.
  """
  def name(%Project{parent_id: id}, _backend, _request) when not is_nil(id), do: :ok

  def name(%Project{auto_title: false}, _backend, _request), do: :ok

  def name(%Project{} = project, backend, request) do
    if enabled?() do
      Task.Supervisor.start_child(Clay.TaskSup, fn -> run(project.id, backend, request) end)
    end

    :ok
  end

  defp run(id, backend, request) do
    with {:ok, project} <- Projects.get(id),
         first when is_binary(first) <- Chat.first_request(project) || request,
         true <- draft?(project, first) or settle(project),
         name when is_binary(name) <- suggest(backend, project, first, request, replies(project)),
         # A turn or a page that started meanwhile may have named it already.
         {:ok, project} <- Projects.get(id),
         true <- draft?(project, first) do
      Projects.update(project, title: name, auto_title: false, move_folder: true)
      Chat.broadcast(Project.key(project), {:project, :renamed})
      Logger.info("#{id}: named #{inspect(name)}")
      Clay.Agent.follow_title(id)
    end
  end

  @doc """
  Moves a named project's folder to its name (`Clay.Projects.move_to_title/1`)
  and Claude's saved sessions with it. `Clay.Agent` calls it once the
  project is quiet, `folder_delay/0` after its turn or its name.
  """
  def move_folder(%Project{} = project) do
    case Projects.move_to_title(project) do
      {:ok, %{dir: to} = moved} when to != project.dir ->
        Clay.Agent.Claude.move_sessions(project.dir, to)
        Chat.broadcast(Project.key(moved), {:project, :renamed})
        Logger.info("#{project.id}: moved #{project.dir} to #{to}")

      {:ok, _unchanged} ->
        :ok

      {:error, reason} ->
        Logger.warning("#{project.id}: couldn't move #{project.dir}: #{inspect(reason)}")
    end
  end

  @doc "How long a project stays quiet before its folder moves: renders after a turn settle first."
  def folder_delay, do: config(:folder_delay, to_timeout(second: 30))

  # A project from before the mark whose title is its own: never looked at again.
  defp settle(project) do
    Projects.update(project, auto_title: false)
    false
  end

  @doc """
  The small model's name for a project from its first request, the latest
  and what the agent replied, or nil.
  """
  def suggest(backend, %Project{} = project, first, request, replies \\ []) do
    backend
    |> SmallModel.ask(project, @system, prompt(first, request, replies), timeout: 90_000)
    |> clean()
  end

  # The agent's first replies say what it made; its last says where things stand.
  defp replies(project) do
    last =
      project
      |> Chat.history(40)
      |> Enum.reverse()
      |> Enum.find_value(fn e -> e["kind"] == "assistant" && e["text"] end)

    Enum.uniq(Chat.earliest_texts(project, "assistant", 6) ++ List.wrap(last))
  end

  @doc false
  def draft?(%Project{auto_title: auto}, _first) when is_boolean(auto), do: auto

  # From before the mark: the first words of the first request, or New project,
  # with or without a number.
  def draft?(%Project{title: title}, first) do
    drafts = [Projects.draft_title(first), "New project"]
    title in drafts or String.replace(title, ~r/ \d+\z/, "") in drafts
  end

  @doc false
  def prompt(first, request, replies \\ []) do
    latest =
      if String.trim(request || "") in ["", String.trim(first)],
        do: "",
        else: "\n\nTheir latest message:\n#{clip(request, 1500)}"

    said =
      case replies do
        [] ->
          ""

        replies ->
          "\n\nThe design agent replied, oldest first:\n" <>
            Enum.map_join(replies, "\n", &("- " <> clip(&1, 400)))
      end

    "The person asked:\n#{clip(first, 1500)}#{latest}#{said}"
  end

  defp clip(text, n), do: String.slice(text, 0, n)

  @doc false
  # One short name with a letter or digit; nil drops it.
  def clean(name) when is_binary(name) do
    name =
      name
      |> String.split("\n", trim: true)
      |> List.first("")
      |> String.trim()
      |> String.trim(~s("))
      |> String.trim("“")
      |> String.trim("”")
      |> String.trim_trailing(".")
      |> String.trim()

    cond do
      String.upcase(name) == "SKIP" -> nil
      Projects.slugify(name) == "" -> nil
      String.length(name) > 48 -> nil
      true -> upcase_first(name)
    end
  end

  def clean(_name), do: nil

  defp upcase_first(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest

  defp config(key, default),
    do: Keyword.get(Application.get_env(:clay, :namer, []), key, default)
end
