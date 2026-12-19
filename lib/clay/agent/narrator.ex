defmodule Clay.Agent.Narrator do
  @moduledoc """
  Narrates a running agent turn for the person waiting on it (DESIGN.md
  6.2). A small, fast model (`claude-haiku-5-5` beside Claude,
  `gpt-6-luna` beside Codex) reads what the agent just did and writes one
  plain line, such as "Sketching a bat whose wings swing on printed pins".
  Each line is a chat entry of kind `narration`; the page folds it into the
  turn's activity line, whose label is the newest.

  One narrator runs per local turn, started and stopped by `Clay.Agent`,
  which feeds it notes (`note/2`): the request when the turn starts, then
  each tool call, its result, Codex's reasoning summaries, and what a
  streaming file has become (`Clay.Agent.Activity.milestone/1`). It writes
  an opening line from the request, then at most one line every `gap`
  milliseconds while there is something new (twice that after 8 lines,
  three times after 16), one call at a time. A reply from the agent hushes
  it until the agent does something again, so no line lands after the agent
  has had its say. A narration that fails or says nothing new is dropped:
  the activity line still shows each step.

  Configured with `config :clay, :narrator, enabled: true, gap: 8_000`; the
  models are `Clay.Agent.SmallModel`'s. Hosted turns run on the worker and
  have no narrator.
  """
  use GenServer, restart: :temporary

  alias Clay.{Chat, Projects}
  alias Clay.Agent.SmallModel

  @system """
  You narrate a design agent's work, live, for the person waiting on it in Clay, an app that designs things to 3D print or laser cut.
  Reply with one line of at most 12 words saying what is happening now, in the present tense, starting with a verb, like "Sketching a bat whose wings swing on printed pins".
  Use the person's words and the design's own terms: parts, shapes, sizes, fits, how it prints or cuts. Never name tools, files, code, functions or parameters, and never say "the agent", "I" or "you".
  Say only what the notes show the agent doing now: never what it did before or will do next, and never a guess.
  Say something new each time; never repeat or reword an earlier line.
  If nothing new is worth saying, reply SKIP.
  Write in the language the person wrote in.
  """

  @max_notes 12

  def enabled?, do: config(:enabled, true) and not Clay.Hosted.enabled?()

  @doc """
  Starts a narrator for a turn on `project` that `backend` runs, or returns
  nil. Narration never costs the turn: any failure here is no narrator.
  """
  def start(_project, backend, _request)
      when backend in [Clay.Agent.Antigravity, Clay.Agent.Grok],
      do: nil

  def start(project, backend, request) do
    if enabled?() do
      case DynamicSupervisor.start_child(
             Clay.NarratorSup,
             {__MODULE__, {project.id, backend, request}}
           ) do
        {:ok, pid} -> pid
        _ -> nil
      end
    end
  catch
    :exit, _ -> nil
  end

  def note(nil, _note), do: :ok
  def note(pid, note), do: GenServer.cast(pid, {:note, note})

  def hush(nil), do: :ok
  def hush(pid), do: GenServer.cast(pid, :hush)

  def stop(nil), do: :ok

  def stop(pid) do
    DynamicSupervisor.terminate_child(Clay.NarratorSup, pid)
    :ok
  catch
    :exit, _ -> :ok
  end

  def start_link({project_id, backend, request}),
    do: GenServer.start_link(__MODULE__, {project_id, backend, request})

  @impl GenServer
  def init({project_id, backend, request}) do
    Process.flag(:trap_exit, true)
    send(self(), :tick)

    {:ok,
     %{
       project_id: project_id,
       backend: backend,
       request: request,
       lines: [],
       notes: [],
       opened: false,
       hushed: false,
       task: nil,
       timer: nil,
       last_at: nil
     }}
  end

  @impl GenServer
  def handle_cast({:note, note}, state) do
    notes = Enum.take(state.notes ++ [note], -@max_notes)
    {:noreply, narrate(%{state | notes: notes, hushed: false})}
  end

  def handle_cast(:hush, state) do
    {:noreply, %{cancel(state) | notes: [], hushed: true}}
  end

  @impl GenServer
  def handle_info(:tick, state), do: {:noreply, narrate(%{state | timer: nil})}

  def handle_info({ref, line}, %{task: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    state = %{state | task: nil}

    state =
      case clean(line, state.lines) do
        nil ->
          state

        line ->
          Chat.append(Projects.get!(state.project_id), :narration, text: line)
          %{state | lines: state.lines ++ [line]}
      end

    {:noreply, narrate(state)}
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{task: %Task{ref: ref}} = state),
    do: {:noreply, narrate(%{state | task: nil})}

  def handle_info(_message, state), do: {:noreply, state}

  @impl GenServer
  def terminate(_reason, state) do
    cancel(state)
    :ok
  end

  # The opening line needs only the request; later ones need something new.
  defp narrate(%{task: nil, hushed: false, opened: opened, notes: notes} = state)
       when not opened or notes != [] do
    wait = if state.last_at, do: state.last_at + gap(state.lines) - now(), else: 0

    cond do
      wait > 0 and is_nil(state.timer) ->
        %{state | timer: Process.send_after(self(), :tick, wait)}

      wait > 0 ->
        state

      true ->
        prompt = prompt(state.request, state.lines, state.notes)
        {backend, project_id} = {state.backend, state.project_id}

        task =
          Task.Supervisor.async_nolink(Clay.TaskSup, fn ->
            SmallModel.ask(backend, Projects.get!(project_id), @system, prompt)
          end)

        %{state | task: task, notes: [], opened: true, last_at: now()}
    end
  end

  defp narrate(state), do: state

  # The gap widens as a turn goes on, every 8 lines, so a long turn's
  # narration stays a summary and doesn't crowd the chat's history.
  defp gap(lines), do: config(:gap, 8_000) * (1 + div(length(lines), 8))

  defp cancel(%{task: task, timer: timer} = state) do
    if task, do: Task.shutdown(task, :brutal_kill)
    if timer, do: Process.cancel_timer(timer)
    %{state | task: nil, timer: nil}
  end

  @doc false
  def prompt(request, lines, notes) do
    so_far =
      case lines do
        [] -> "Nothing yet: this is the opening line, from the request alone."
        lines -> lines |> Enum.with_index(1) |> Enum.map_join("\n", fn {l, i} -> "#{i}. #{l}" end)
      end

    happened =
      case notes do
        [] -> "The agent just started."
        notes -> Enum.map_join(notes, "\n", &("- " <> describe(&1)))
      end

    """
    The person asked:
    #{clip(request, 800)}

    Narrated so far:
    #{so_far}

    What the agent did since, oldest first:
    #{happened}
    """
  end

  defp describe({:call, name, %{"file_path" => path} = input})
       when name in ~w(Write Edit MultiEdit) do
    body = input["content"] || input["new_string"] || ""
    "#{verb(name)} #{Path.basename(path)}:\n#{clip(body, 1500)}"
  end

  defp describe({:call, name, %{"file_path" => path}}), do: "#{name} #{Path.basename(path)}"
  defp describe({:call, name, %{"command" => cmd}}), do: "Ran #{name}: #{clip(cmd, 200)}"
  defp describe({:call, name, %{"pattern" => pattern}}), do: "Searched (#{name}) for #{pattern}"
  defp describe({:call, name, input}), do: "Used #{name} with #{clip(Jason.encode!(input), 400)}"
  defp describe({:result, text}), do: "It answered: " <> clip(text, 500)
  defp describe({:thought, text}), do: "Reasoned: " <> clip(text, 800)

  defp describe({:writing, file, excerpt}),
    do: "Is writing #{file || "a file"}; the latest part:\n#{clip_end(excerpt, 1500)}"

  defp verb("Write"), do: "Wrote"
  defp verb(_edit), do: "Edited"

  defp clip(text, n) when is_binary(text) do
    if String.length(text) > n, do: String.slice(text, 0, n) <> "…", else: text
  end

  defp clip(_text, _n), do: ""

  defp clip_end(text, n) do
    if String.length(text) > n, do: "…" <> String.slice(text, -n, n), else: text
  end

  @doc false
  # One line, no quotes or closing period, not a repeat; nil drops it.
  def clean(line, lines) when is_binary(line) do
    line =
      line
      |> String.split("\n", trim: true)
      |> List.first("")
      |> String.trim()
      |> String.trim(~s("))
      |> String.trim("“")
      |> String.trim("”")
      |> String.trim_trailing(".")
      |> String.trim()

    cond do
      line == "" or Regex.match?(~r/\bSKIP\b/i, line) -> nil
      String.length(line) > 120 or length(String.split(line)) > 16 -> nil
      String.downcase(line) in Enum.map(lines, &String.downcase/1) -> nil
      true -> line
    end
  end

  def clean(_line, _lines), do: nil

  defp config(key, default),
    do: Keyword.get(Application.get_env(:clay, :narrator, []), key, default)

  defp now, do: System.monotonic_time(:millisecond)
end
