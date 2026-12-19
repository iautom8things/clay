defmodule Clay.Proposals.Metrics do
  @moduledoc "Turn measurements from saved chat and the same checks used by eval."
  alias Clay.{Chat, Project, Scene}
  alias Clay.Agent.Usage

  @doc "Reported live usage. Missing counts or prices stay unknown."
  def live_usage(nil),
    do: %{
      "tokens" => nil,
      "cost_usd" => nil,
      "payer" => nil,
      "plan" => nil,
      "pricing_basis" => nil
    }

  def live_usage(usage) do
    counts = Usage.sum([usage])

    %{
      "tokens" =>
        if(counts && Enum.all?(Map.values(counts), &is_number/1),
          do: Enum.sum(Map.values(counts))
        ),
      "cost_usd" => Usage.total_cost([usage]),
      "payer" => usage["payer"],
      "plan" => usage["plan"],
      "pricing_basis" => usage["pricing_basis"],
      "runtime_model" => get_in(usage, ["runtime", "model"]),
      "runtime_effort" => get_in(usage, ["runtime", "effort"]),
      "requested_model" => get_in(usage, ["requested", "model"]),
      "passed_model" => get_in(usage, ["passed", "model"])
    }
  end

  @doc "Latest-copy checks omit print rotations and full evaluation scoring."
  def cheap(project, checks \\ nil) do
    checks =
      checks ||
        fn project ->
          %{
            "fit" => measured(Clay.Assembly.check_fit(project)),
            "mechanics" => measured(Clay.Mechanics.check(project, sequence: false))
          }
        end

    task = Task.Supervisor.async_nolink(Clay.TaskSup, fn -> checks.(project) end)
    timeout = Application.get_env(:clay, :proposal_copy_check_timeout, to_timeout(second: 30))

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} ->
        result

      _ ->
        %{
          "fit" => nil,
          "mechanics" => nil,
          "warning" => "Copy checks did not finish. Their result is unknown"
        }
    end
  end

  defp measured({:ok, result}), do: result
  defp measured({:error, reason}), do: %{"pass" => nil, "warning" => reason}

  def turn(project, started) do
    finished = DateTime.utc_now()
    rows = Enum.filter(Chat.history(project, 100_000), &since?(&1["at"], started))
    usage = for %{"usage" => %{} = usage} <- rows, do: usage
    replies = for %{"kind" => "assistant", "text" => text} <- rows, do: text
    picture = Enum.find(rows, &picture?/1)

    failure =
      Enum.find_value(rows, fn row ->
        row["kind"] == "status" && row["level"] == "error" && row["text"]
      end)

    tokens = Usage.sum(usage)

    {%{
       "started_at" => DateTime.to_iso8601(started),
       "finished_at" => DateTime.to_iso8601(finished),
       "minutes" => DateTime.diff(finished, started, :millisecond) / 60_000,
       "first_picture_seconds" => picture && seconds(picture["at"], started),
       "tool_calls" => Enum.count(rows, &(&1["kind"] == "tool")),
       "cost_usd" => Usage.total_cost(usage),
       "pricing_basis" => pricing_basis(usage),
       "payer" => payer(usage),
       "plan" => usage |> Enum.map(& &1["plan"]) |> Enum.reject(&is_nil/1) |> List.last(),
       "runtime_model" =>
         usage
         |> Enum.map(&get_in(&1, ["runtime", "model"]))
         |> Enum.reject(&is_nil/1)
         |> List.last(),
       "runtime_effort" =>
         usage
         |> Enum.map(&get_in(&1, ["runtime", "effort"]))
         |> Enum.reject(&is_nil/1)
         |> List.last(),
       "requested_model" =>
         usage
         |> Enum.map(&get_in(&1, ["requested", "model"]))
         |> Enum.reject(&is_nil/1)
         |> List.last(),
       "passed_model" =>
         usage
         |> Enum.map(&get_in(&1, ["passed", "model"]))
         |> Enum.reject(&is_nil/1)
         |> List.last(),
       "tokens" =>
         if(tokens && Enum.all?(Map.values(tokens), &is_number/1),
           do: Enum.sum(Map.values(tokens))
         ),
       "parts" => Enum.count(Scene.load(project).objects, &(&1.role == "part")),
       "has_question" => open_question?(rows),
       "render_ok" => nil,
       "checks" => nil,
       "summary" => replies |> List.last("") |> String.trim() |> String.slice(0, 2000)
     }, failure}
  end

  # The turn ended on a question when nothing the person said follows it.
  defp open_question?(rows) do
    rows
    |> Enum.filter(&(&1["kind"] in ~w(question user)))
    |> List.last()
    |> case do
      %{"kind" => "question"} -> true
      _ -> false
    end
  end

  defp pricing_basis(rows) do
    case rows |> Enum.map(& &1["pricing_basis"]) |> Enum.filter(&is_binary/1) |> Enum.uniq() do
      [] -> nil
      sources -> Enum.join(sources, "; ")
    end
  end

  defp payer(usage) do
    case usage |> Enum.map(& &1["payer"]) |> Enum.uniq() do
      [payer] -> payer
      _ -> nil
    end
  end

  @doc "Usage totals or medians, separated by provider and payer. Plan windows are latest reports."
  def usage(rows, aggregate) when aggregate in [:sum, :median] do
    rows
    |> Enum.group_by(fn {backend, metrics} -> {backend, metrics["payer"]} end)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(fn {{backend, payer}, rows} ->
      measurements = Enum.map(rows, &elem(&1, 1))

      latest =
        measurements
        |> Enum.filter(&is_map(&1["plan"]))
        |> Enum.max_by(&(&1["finished_at"] || ""), fn -> %{} end)

      Map.merge(
        %{
          "backend" => backend,
          "payer" => payer,
          "agents" => length(rows),
          "pricing_basis" => pricing_basis(measurements),
          "plan" => latest["plan"],
          "at" => latest["finished_at"]
        },
        Map.new(~w(tokens cost_usd), fn field ->
          values = Enum.map(measurements, & &1[field]) |> Enum.filter(&is_number/1)
          {field, aggregate(values, aggregate)}
        end)
      )
      |> Map.put(
        "partial_tokens",
        aggregate == :sum && Enum.any?(measurements, &is_nil(&1["tokens"]))
      )
      |> Map.put(
        "partial_cost_usd",
        aggregate == :sum && Enum.any?(measurements, &is_nil(&1["cost_usd"]))
      )
    end)
  end

  defp aggregate([], _), do: nil
  defp aggregate(values, :sum), do: Enum.sum(values)

  defp aggregate(values, :median) do
    values = Enum.sort(values)
    n = length(values)

    if rem(n, 2) == 1,
      do: Enum.at(values, div(n, 2)),
      else: (Enum.at(values, div(n, 2) - 1) + Enum.at(values, div(n, 2))) / 2
  end

  @doc "Saved Main changes and uncopied draft names for proposal cards."
  def changes(project, baseline) do
    changed =
      case Clay.Workpad.Drafts.Copy.project_hashes(project) do
        {:ok, hashes} ->
          (Map.keys(hashes) ++ Map.keys(baseline))
          |> Enum.uniq()
          |> Enum.sort()
          |> Enum.filter(&(hashes[&1] != baseline[&1]))

        _ ->
          nil
      end

    uncopied = Clay.Workpad.Drafts.uncopied(project, nil) |> Enum.map(& &1["name"])

    %{
      "changed" => changed,
      "changed_objects" => changed,
      "uncopied" => uncopied,
      "only_in_draft" => uncopied != []
    }
  end

  def score(project, mcp \\ &call/3) do
    task =
      Task.Supervisor.async_nolink(Clay.TaskSup, fn ->
        score = Application.get_env(:clay, :proposal_score_fun, &Clay.Eval.Score.proposal/2)
        score.(project, mcp)
      end)

    timeout = Application.get_env(:clay, :proposal_check_timeout, to_timeout(minute: 10))

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      {:exit, _} -> unknown("Checks stopped before producing a result")
      nil -> unknown("Checks timed out. Their result is unknown")
    end
  end

  def unknown(reason) do
    %{
      "render_ok" => nil,
      "checks" => %{
        "pass" => 0,
        "warn" => 1,
        "fail" => 0,
        "items" => [%{"check" => "checks", "pass" => nil, "detail" => reason}]
      }
    }
  end

  defp call(%Project{} = project, name, args) do
    name |> Clay.MCP.Tools.call(args, project.id) |> stringify() |> Clay.Eval.MCP.result()
  end

  defp stringify(result), do: result |> Jason.encode!() |> Jason.decode!()
  defp since?(nil, _), do: false

  defp since?(at, started) do
    case DateTime.from_iso8601(at) do
      {:ok, at, _} -> DateTime.compare(at, started) != :lt
      _ -> false
    end
  end

  defp picture?(%{"kind" => "pad_item", "pictures" => [_ | _]}), do: true
  defp picture?(%{"kind" => "image"}), do: true
  defp picture?(_), do: false

  defp seconds(at, started) do
    {:ok, at, _} = DateTime.from_iso8601(at)
    max(DateTime.diff(at, started, :millisecond) / 1000, 0)
  end
end
