defmodule Clay.Eval.Run do
  @moduledoc """
  One run of one scenario (docs/EVAL.md): a new project in the workspace, the
  scripted conversation with the real agent, the score, and cleanup. A run
  that fails keeps its project for inspection; one that passes deletes it
  unless `keep` is set.
  """

  alias Clay.{Chat, History, Mechanics, Pipeline, Project, Projects, Scene}
  alias Clay.Agent.{Guard, Usage}
  alias Clay.Eval.{Scenario, Score, Talk, Turn}
  alias Clay.Workpad.Drafts

  # A run is stopped at twice its expected wall clock, or this without one.
  @default_limit_minutes 20

  # Draws the mat photo and prints its tools' true footprints, which the
  # agent never sees: trace_truth scores the traced pockets against them.
  @synth """
  import json, sys
  from clay_py import synth, synth3d
  kind, out, args = sys.argv[1], sys.argv[2], json.loads(sys.argv[3])
  result = (synth3d if kind == "synth3d_mat" else synth).photo(out, **args)
  def rings(poly):
      poly = max(getattr(poly, "geoms", [poly]), key=lambda g: g.area)
      return [list(poly.exterior.coords), *[list(r.coords) for r in poly.interiors]]
  tools = [{"name": t["name"], "polygon": rings(t["polygon"]), "thickness": t.get("thickness")} for t in result["objects"]]
  print(json.dumps({"tools": tools}))
  """

  @doc """
  Runs `scenario` once as run number `n` and returns its report entry (string
  keys, ready for report.json). Options:

    * `:slug` - the project to create, `zt_eval_<scenario>_<time>`
    * `:backend` - `"claude"` or `"codex"`
    * `:mcp` - calls a Clay tool: `(project, tool, args) -> {:ok | :error, text}`
    * `:out` - the results directory; the final look is copied to its
      `looks/<slug>.png`
    * `:keep` - keep the project even when the run passes
    * `:log` - receives progress lines
  """
  @spec run(Scenario.t(), pos_integer(), keyword()) :: map()
  def run(%Scenario{} = scenario, n, opts) do
    log = opts[:log] || fn _line -> :ok end
    started = System.monotonic_time(:millisecond)
    limit = 2 * (scenario.expect["max_minutes"] || @default_limit_minutes)

    base = %{
      "scenario" => scenario.name,
      "title" => scenario.title,
      "run" => n,
      "slug" => opts[:slug],
      "backend" => opts[:backend],
      "lineup_entry" => opts[:lineup_entry],
      "metadata" => scenario.metadata,
      "passed" => false,
      "error" => nil,
      "checks" => [],
      "look" => nil,
      "kept" => nil,
      "usage" => nil,
      "turn_usage" => [],
      "estimated_cost_usd" => nil
    }

    case create(opts[:slug], scenario, opts[:backend], opts[:agent_settings] || %{}) do
      {:ok, project} ->
        deadline = started + round(limit * 60_000)
        result = attempt(project, scenario, started, deadline, opts, log)
        finish(Map.merge(base, result), project, opts[:keep])

      {:error, msg} ->
        %{base | "error" => "couldn't create the project: #{msg}"}
    end
  end

  defp create(slug, scenario, backend, settings) do
    with {:ok, project} <- Projects.create(slug) do
      {:ok,
       Projects.update(project,
         title: "Eval: #{scenario.title}",
         agent_backend: backend,
         agent_settings: settings
       )}
    end
  rescue
    e in File.Error -> {:error, Exception.message(e)}
  end

  defp attempt(project, scenario, started, deadline, opts, log) do
    with {:ok, images, truth, notes} <- setup(project, scenario.setup, opts[:mcp]) do
      talk = converse(project, scenario, images, deadline, opts[:mcp], log)
      minutes = (System.monotonic_time(:millisecond) - started) / 60_000
      log.("scoring")

      facts = %{
        calls: talk.calls,
        replies: talk.replies,
        turn_log: talk.turn_log,
        baseline: talk.baseline,
        minutes: minutes,
        truth: truth
      }

      talk
      |> summary(minutes)
      |> Map.update!("notes", &(notes ++ &1))
      |> Map.merge(score(project, scenario.expect, facts, opts, talk.error))
    else
      {:error, msg} -> %{"error" => msg}
    end
  rescue
    e -> %{"error" => Exception.format(:error, e, __STACKTRACE__)}
  catch
    kind, reason -> %{"error" => Exception.format(kind, reason, __STACKTRACE__)}
  end

  defp score(project, expect, facts, opts, error) do
    score = Score.run(project, expect, facts, opts[:mcp])

    %{
      "checks" => score.checks,
      "passed" => is_nil(error) and Enum.all?(score.checks, & &1["pass"]),
      "look" => keep_look(score.look, opts[:out], project.slug),
      "scene" => score.scene
    }
  rescue
    e -> %{"error" => Exception.format(:error, e, __STACKTRACE__)}
  catch
    kind, reason -> %{"error" => Exception.format(kind, reason, __STACKTRACE__)}
  end

  defp finish(result, project, keep) do
    if keep || not result["passed"] do
      %{result | "kept" => project.dir}
    else
      History.settle()
      File.rm_rf!(project.dir)
      result
    end
  end

  ## Setup

  @doc """
  Sets `project` up as a scenario's `setup` says: the scene as given (with
  Clay's defaults filled in), the files, media, attachments and mat photo as
  uploads, and a first render, as if the user had built the scene on the
  phone. Returns `{:ok, images for the first message, the mat photo's true
  tools or nil, notes for the report}`. Public so a check can be proved on a
  project set up exactly as a run's.
  """
  @spec setup(Project.t(), map(), Score.mcp()) ::
          {:ok, [String.t()], list() | nil, [String.t()]} | {:error, String.t()}
  def setup(project, setup, mcp) do
    Enum.each(setup["media"] || [], &Pipeline.store_upload(project, &1, Path.basename(&1)))

    for {to, from} <- setup["files"] || %{} do
      dest = Path.join(project.dir, to)
      File.mkdir_p!(Path.dirname(dest))
      File.cp!(from, dest)
    end

    # Files the user attaches to the first message, as a photo picked in the chat.
    attached =
      for path <- setup["attach"] || [],
          do:
            project
            |> Pipeline.store_upload(path, Path.basename(path))
            |> Path.relative_to(project.dir)

    with :ok <- put_scene(project, setup["scene"]),
         {:ok, images, truth} <- synth_mat(project, setup) do
      {:ok, attached ++ images, truth, first_render(project, setup["scene"], mcp)}
    end
  end

  defp put_scene(_project, nil), do: :ok

  defp put_scene(project, %{"objects" => objects} = scene) do
    with :ok <- Scene.replace_file(project, ~s({"version": 1, "objects": []}\n)),
         {:ok, _objects} <- Scene.add_objects(project, objects),
         {:ok, _joints} <- put_joints(project, scene["joints"]) do
      :ok
    else
      {:error, msg} -> {:error, "setup.scene: #{msg}"}
    end
  end

  # Written as they are, without validating them: a setup may start from a scene saved
  # before a rule tightened (Clay.Scene.broken/1), as the user's own project can.
  defp put_joints(_project, nil), do: {:ok, []}

  defp put_joints(project, joints) do
    with {:ok, json} <- File.read(Scene.path(project)),
         {:ok, map} <- Jason.decode(json),
         :ok <-
           Scene.replace_file(
             project,
             Jason.encode!(Map.put(map, "joints", joints), pretty: true)
           ) do
      {:ok, joints}
    end
  end

  defp synth_mat(project, setup) do
    case Enum.find(~w(synth3d_mat synth_mat), &setup[&1]) do
      nil -> {:ok, [], nil}
      kind -> synth_mat(project, kind, setup[kind])
    end
  end

  defp synth_mat(project, kind, args) do
    tmp = Path.join(System.tmp_dir!(), "clay_eval_mat_#{System.unique_integer([:positive])}")
    photo = Path.join(tmp, "mat.jpg")
    File.mkdir_p!(tmp)

    try do
      uv = System.find_executable("uv") || Path.expand("~/.local/bin/uv")
      py = Application.fetch_env!(:clay, :py_project)
      argv = ["run", "--quiet", "--project", py, "python", "-c", @synth, kind, photo]

      with {out, 0} <- Clay.Process.cmd(uv, argv ++ [Jason.encode!(args)], stderr_to_stdout: true),
           {:ok, %{"tools" => tools}} <-
             out |> String.split("\n", trim: true) |> List.last("") |> Jason.decode() do
        stored = Pipeline.store_upload(project, photo, "mat.jpg")
        {:ok, [Path.relative_to(stored, project.dir)], tools}
      else
        {out, status} when is_binary(out) ->
          tail = out |> String.split("\n", trim: true) |> Enum.take(-3) |> Enum.join(" / ")
          {:error, "setup.#{kind} failed (exit #{status}): #{tail}"}

        _ ->
          {:error, "setup.#{kind} printed no tools"}
      end
    after
      File.rm_rf(tmp)
    end
  end

  defp first_render(_project, nil, _mcp), do: []
  # A blank project: there's nothing to render yet, and nothing wrong.
  defp first_render(_project, %{"objects" => []}, _mcp), do: []

  defp first_render(project, _scene, mcp) do
    case mcp.(project, "look", %{"views" => ["iso"]}) do
      {:ok, _text} -> []
      {:error, text} -> ["The setup scene doesn't render: #{text}"]
    end
  end

  ## The conversation

  defp converse(project, scenario, images, deadline, mcp, log) do
    [first | rest] = scenario.turns

    talk = %{
      baseline: History.fingerprint(project),
      session: nil,
      turns: 0,
      seconds: [],
      usage: [],
      replies: [],
      calls: [],
      turn_log: [],
      questions: [],
      notes: [],
      guard: [],
      stopped: nil,
      error: nil
    }

    say(project, scenario, {first, images}, rest, talk, {deadline, mcp, log})
  end

  # Sends one message and runs Main advice without an extra agent turn,
  # then answers the question the turns asked, or sends the next scripted
  # turn, or stops (docs/EVAL.md).
  defp say(project, scenario, {text, images}, rest, talk, {deadline, mcp, log} = env) do
    at = DateTime.utc_now()
    left = length(rest)
    message_at = if talk[:left] == left, do: talk.message_at, else: at

    talk =
      Map.merge(talk, %{
        left: left,
        message_at: message_at,
        request: text
      })

    Drafts.save_turn(project, message_at)
    seen = length(entries(project))
    Chat.append(project, :user, text: text, images: images)
    log.("turn #{talk.turns + 1}: #{String.slice(text, 0, 70)}")
    turn = Turn.run(project, text, images, talk.session, deadline)

    # ask_user writes the question to the chat on the service's side.
    raw = for %{"kind" => "question"} = q <- Enum.drop(entries(project), seen), do: q
    talk = add_turn(project, talk, turn, Enum.map(raw, &question/1), true, at)
    {talk, turn} = guard(project, talk, turn, raw, deadline, mcp, log)

    asked = for %{"kind" => "question"} = q <- Enum.drop(entries(project), seen), do: question(q)
    talk = %{talk | questions: talk.questions ++ asked}

    cond do
      turn.timed_out ->
        %{talk | stopped: "hit the run's time limit", error: turn.error}

      turn.error ->
        %{talk | stopped: turn.error, error: turn.error}

      talk.turns >= scenario.max_turns ->
        stopped = "max_turns (#{scenario.max_turns})"
        %{talk | stopped: if(asked != [], do: stopped <> " with a question open", else: stopped)}

      asked != [] ->
        # The phone shows only the newest question, so that's the one answered.
        {reply, rule} = Scenario.answer(scenario, List.last(asked))
        answered = List.update_at(talk.questions, -1, &%{&1 | "answer" => reply, "rule" => rule})
        say(project, scenario, {reply, []}, rest, %{talk | questions: answered}, env)

      rest != [] ->
        say(project, scenario, {hd(rest), []}, tl(rest), talk, env)

      true ->
        %{talk | stopped: "nothing left to say"}
    end
  end

  defp add_turn(project, talk, turn, asked, user?, at) do
    %{
      talk
      | session: turn.session,
        turns: talk.turns + if(user?, do: 1, else: 0),
        seconds: talk.seconds ++ [turn.seconds],
        usage: talk.usage ++ [turn.usage],
        replies: talk.replies ++ turn.replies,
        calls: talk.calls ++ turn.calls,
        turn_log:
          talk.turn_log ++
            [
              %{
                requested: user?,
                replies: turn.replies,
                calls: turn.calls,
                asked: asked != [],
                left: talk.left,
                at: at,
                fingerprint: History.fingerprint(project)
              }
            ],
        notes: talk.notes ++ turn.notes
    }
  end

  # The same visible advisory check as Agent, with its external check over MCP.
  defp guard(_project, talk, %{timed_out: true} = turn, _raw, _deadline, _mcp, _log),
    do: {talk, turn}

  defp guard(_project, talk, %{error: error} = turn, _raw, _deadline, _mcp, _log)
       when is_binary(error), do: {talk, turn}

  defp guard(project, talk, turn, _raw, _deadline, mcp, _log) do
    check = fn project ->
      case mcp.(project, "check_assembly", %{}) do
        {:ok, _text} -> {:ok, Mechanics.report(project)}
        {:error, msg} -> {:error, msg}
      end
    end

    Guard.run(project, check)
    {talk, turn}
  end

  defp entries(project), do: Chat.history(project, 1_000_000)

  defp question(entry) do
    options = entry["options"] || []

    %{
      "text" => entry["text"],
      "options" => Enum.map(options, &if(is_map(&1), do: &1["label"], else: &1)),
      "pictures" => Enum.any?(options, &(is_map(&1) and is_binary(&1["image"]))),
      "answer" => nil,
      "rule" => nil
    }
  end

  defp summary(talk, minutes) do
    words = Enum.map(talk.replies, &Talk.words/1)

    %{
      "session" => talk.session,
      "error" => talk.error,
      "stopped" => talk.stopped,
      "wall_seconds" => Float.round(minutes * 60, 3),
      "minutes" => Float.round(minutes, 2),
      "turns" => talk.turns,
      "turn_seconds" => Enum.map(talk.seconds, &Float.round(&1 * 1.0, 1)),
      "turn_usage" => talk.usage,
      "usage" => Usage.sum(Enum.reject(talk.usage, &is_nil/1)),
      "estimated_cost_usd" =>
        if(Enum.all?(talk.usage, &is_map/1), do: Usage.total_cost(talk.usage)),
      "tool_calls" => Enum.frequencies_by(talk.calls, & &1["name"]),
      "tool_errors" =>
        talk.calls |> Enum.filter(& &1["error"]) |> Enum.frequencies_by(& &1["name"]),
      "replies" => talk.replies,
      "reply_words" => %{
        "longest" => Enum.max(words, fn -> 0 end),
        "mean" => if(words == [], do: 0, else: Float.round(Enum.sum(words) / length(words), 1))
      },
      "questions" => talk.questions,
      "guard" => talk.guard,
      "notes" => talk.notes
    }
  end

  # The project may be deleted, so the look lives on in the results, which
  # point at it relative to themselves.
  defp keep_look(nil, _out, _slug), do: nil

  defp keep_look(path, out, slug) do
    rel = "looks/#{slug}.png"
    File.mkdir_p!(Path.join(out, "looks"))

    case File.cp(path, Path.join(out, rel)) do
      :ok -> rel
      {:error, _} -> nil
    end
  end
end
