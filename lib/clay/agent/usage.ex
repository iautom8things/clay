defmodule Clay.Agent.Usage do
  @moduledoc "Local CLI token estimates for the app and eval runner. Hosted usage uses the ledger."

  alias Clay.{Chat, Projects}
  alias Clay.Agent.Catalog

  @categories ~w(ordinary_input cache_write cache_read output)
  @max_tokens 9_223_372_036_854_775_807

  @type counts :: %{String.t() => non_neg_integer() | float() | nil}
  @type scope ::
          :turn
          | {:result, String.t() | nil}
          | :session
          | {:session, counts() | nil}
          | {:message, String.t()}
  @type payer :: :plan | :api_key | :clay | :extra_usage

  @typedoc """
  A plan window, as the CLI reports it. `window` is the vendor's name for it,
  an id such as `seven_day` or words such as `weekly`; the line adds "window".
  `used_percent` runs from 0 to 100.
  """
  @type plan :: %{
          source: String.t(),
          label: String.t(),
          window: String.t(),
          used_percent: number(),
          resets_at: DateTime.t() | nil
        }

  def new,
    do: %{
      messages: %{},
      total: nil,
      results: %{},
      cumulative: false,
      baseline: %{},
      cost_baseline: 0,
      invalid: false,
      antigravity_method: nil,
      choice: %{model: nil, effort: nil},
      requested: %{backend: nil, model: nil, effort: nil, default: true},
      passed: %{model: nil, effort: nil},
      runtime: %{model: nil, effort: nil},
      payer: nil,
      plan: nil,
      models: nil
    }

  def new(project, session, args \\ nil) do
    last =
      if session do
        project.agent_usage
        |> Enum.reverse()
        |> Enum.find(&(&1["backend"] == project.agent_backend and &1["session"] == session))
      end

    baseline =
      if session do
        if last && valid_counts?(last["cumulative_usage"]), do: last["cumulative_usage"]
      else
        %{}
      end

    # Older Claude rows stored the session cost as estimated_cost_usd.
    cost_baseline =
      if session,
        do: last && (last["cumulative_cost_usd"] || last["estimated_cost_usd"]),
        else: 0

    passed =
      cond do
        is_list(args) -> passed(args, %{model: nil, effort: nil})
        # Claude's SDK turn names its model and effort in options, not flags.
        is_map(args) -> Map.merge(new().passed, Map.take(args, [:model, :effort]))
        true -> new().passed
      end

    requested_choice = Catalog.command_choice(project, project.agent_backend)

    %{
      new()
      | baseline: baseline,
        cost_baseline: cost_baseline,
        antigravity_method:
          if(project.agent_backend == "antigravity", do: Clay.Agent.Antigravity.Setup.method()),
        choice:
          if(project.agent_backend == "codex" and not is_nil(args),
            do: passed,
            else: Catalog.effective_choice(project, project.agent_backend, session)
          ),
        requested: %{
          backend: project.agent_backend,
          model: requested_choice.model,
          effort: requested_choice.effort,
          default: is_nil(requested_choice.model)
        },
        passed: passed,
        payer:
          cond do
            Clay.Hosted.enabled?() -> :clay
            Clay.Local.enabled?() and project.agent_backend == "codex" -> :plan
            true -> nil
          end
    }
  end

  # The model and effort in the built command's flags or ACP JSON payload.
  defp passed([flag, model | rest], choice) when flag in ["-m", "--model"],
    do: passed(rest, %{choice | model: model})

  defp passed(["--effort", effort | rest], choice), do: passed(rest, %{choice | effort: effort})

  defp passed(["-c", "model_reasoning_effort=" <> value | rest], choice) do
    effort =
      case Jason.decode(value) do
        {:ok, effort} when is_binary(effort) -> effort
        _ -> nil
      end

    passed(rest, %{choice | effort: effort})
  end

  defp passed([script, "{" <> _ = json | rest], choice) do
    if is_binary(script) and String.ends_with?(script, "acp_turn.exs") do
      case Jason.decode(json) do
        {:ok, %{} = payload} ->
          passed(rest, %{
            model: payload["model"] || choice.model,
            effort: payload["effort"] || choice.effort
          })

        _ ->
          passed(rest, choice)
      end
    else
      passed(rest, choice)
    end
  end

  defp passed([_arg | rest], choice), do: passed(rest, choice)
  defp passed([], choice), do: choice

  @doc """
  What the CLI says about the turn (`{:runtime, info}`). Its `model` replaces
  the guess made at turn start while preserving `requested` and `passed`
  separately. The CLI names no effort on some backends, so the effort is the
  one reported, or passed, or the guess when the guess named this model.
  """
  def put_runtime(state, info) do
    reported_model = info[:model] || sole(info[:models])
    model = reported_model || state.choice.model

    choice =
      if model == state.choice.model,
        do: state.choice,
        else: %{model: model, effort: state.passed.effort}

    payer =
      if state.payer in [:clay, :extra_usage],
        do: state.payer,
        else: info[:payer] || state.payer

    choice = if info[:effort], do: %{choice | effort: info.effort}, else: choice

    runtime = %{
      model: reported_model || state.runtime.model,
      effort: info[:effort] || state.runtime.effort
    }

    %{
      state
      | choice: choice,
        runtime: runtime,
        payer: payer,
        models: info[:models] || state.models
    }
  end

  defp sole([model]), do: model
  defp sole(_), do: nil

  @doc "The plan window the CLI reported last in the turn."
  def put_plan(state, plan), do: %{state | plan: plan}

  def claude(usage) do
    normalize(usage, %{
      "ordinary_input" => "input_tokens",
      "cache_write" => "cache_creation_input_tokens",
      "cache_read" => "cache_read_input_tokens",
      "output" => "output_tokens"
    })
  end

  def codex(usage) do
    counts =
      normalize(usage, %{
        "ordinary_input" => "input_tokens",
        "cache_write" => "cache_write_input_tokens",
        "cache_read" => "cached_input_tokens",
        "output" => "output_tokens"
      })

    if counts && counts["cache_read"] + counts["cache_write"] <= counts["ordinary_input"] do
      Map.update!(counts, "ordinary_input", &(&1 - counts["cache_read"] - counts["cache_write"]))
    end
  end

  def antigravity(%{"inputTokens" => _, "outputTokens" => _} = usage) do
    counts =
      normalize(usage, %{
        "ordinary_input" => "inputTokens",
        "cache_write" => "cachedWriteTokens",
        "cache_read" => "cachedReadTokens",
        "output" => "outputTokens"
      })

    thought = usage["thoughtTokens"] || 0

    if counts && is_integer(thought) && thought >= 0 &&
         counts["output"] + thought <= @max_tokens,
       do: Map.update!(counts, "output", &(&1 + thought))
  end

  def antigravity(_), do: nil

  def grok(%{"inputTokens" => _, "outputTokens" => _} = usage) do
    normalized =
      usage
      |> Map.put_new("cachedWriteTokens", usage["cacheCreationTokens"] || 0)
      |> Map.put_new("thoughtTokens", usage["reasoningTokens"] || 0)

    antigravity(normalized)
  end

  def grok(_), do: nil

  def reported?(usage) when is_map(usage),
    do: Enum.any?(~w(input_tokens output_tokens), &Map.has_key?(usage, &1))

  def reported?(_), do: false

  def put(state, _scope, nil), do: %{state | invalid: true}

  def put(state, :turn, counts), do: %{state | total: counts}

  # Claude sends a result for each turn the process runs, keyed by its uuid:
  # its own tokens, and the cost so far. A background task's notification
  # starts another turn. The same result twice counts once.
  def put(state, {:result, id}, counts) do
    results = Map.put(state.results, id, counts)
    total = results |> Map.values() |> Enum.reduce(&add(&2, &1))
    cost = counts["cumulative_cost_usd"] || (state.total || %{})["cumulative_cost_usd"]
    %{state | results: results, total: Map.put(total, "cumulative_cost_usd", cost)}
  end

  def put(state, :session, counts), do: %{state | total: counts, cumulative: true}

  def put(state, {:session, baseline}, counts),
    do: %{state | total: counts, cumulative: true, baseline: baseline}

  def put(state, {:message, id}, counts) do
    messages =
      Map.update(state.messages, id, counts, fn prior ->
        Map.new(@categories, &{&1, max(prior[&1], counts[&1])})
      end)

    %{state | messages: messages}
  end

  def put_stopped_turn(state, _scope, nil), do: put(state, :turn, nil)

  def put_stopped_turn(state, scope, counts) when map_size(state.results) > 0,
    do: put(state, scope, counts)

  def put_stopped_turn(state, {:result, id}, counts) do
    state = %{state | results: %{id => counts}}

    case sum(Map.values(state.messages)) do
      nil ->
        put(state, :turn, counts)

      snapshots ->
        merged =
          Enum.reduce(@categories, counts, &Map.put(&2, &1, max(counts[&1], snapshots[&1])))

        merged =
          if Enum.any?(@categories, &(snapshots[&1] > counts[&1])),
            do: Map.delete(merged, "cumulative_cost_usd"),
            else: merged

        put(state, :turn, merged)
    end
  end

  defp add(total, counts) do
    @categories
    |> Map.new(&{&1, (total[&1] || 0) + (counts[&1] || 0)})
    |> then(&Map.merge(total, &1))
  end

  def summary(state, backend) do
    case summarize(state, backend) do
      nil ->
        nil

      usage ->
        Map.merge(usage, %{
          "model" => state.choice.model,
          "effort" => state.choice.effort,
          "requested" => %{
            "backend" => state.requested.backend || backend,
            "model" => state.requested.model,
            "effort" => state.requested.effort,
            "default" => state.requested.default
          },
          "passed" => %{
            "model" => state.passed.model,
            "effort" => state.passed.effort
          },
          "runtime" => %{
            "model" => state.runtime.model,
            "effort" => state.runtime.effort
          },
          "payer" => state.payer && Atom.to_string(state.payer),
          "plan" => row_plan(state.plan),
          "models" => state.models,
          "default" => cli_default?(state.passed.model)
        })
    end
  end

  # The CLI chose the model, so Catalog's Default can read it back: no model
  # flag, or --model default on a resume. A new conversation with
  # ANTHROPIC_MODEL set ran that model instead.
  defp cli_default?("default"), do: true
  defp cli_default?(nil), do: is_nil(Catalog.env_model())
  defp cli_default?(_model), do: false

  defp row_plan(nil), do: nil

  defp row_plan(plan) do
    %{
      "source" => plan.source,
      "label" => plan.label,
      "window" => plan.window,
      "used_percent" => plan.used_percent,
      "resets_at" => plan.resets_at && DateTime.to_iso8601(plan.resets_at)
    }
  end

  defp summarize(state, "antigravity") do
    Map.merge(if(state.invalid, do: %{}, else: state.total || %{}), %{
      "provider" => "antigravity",
      "auth_method" => state.antigravity_method || Clay.Agent.Antigravity.Setup.method(),
      "estimated_cost_usd" => nil,
      "pricing_basis" => nil
    })
  end

  defp summarize(state, "grok") do
    Map.merge(if(state.invalid, do: %{}, else: state.total || %{}), %{
      "provider" => "grok",
      "estimated_cost_usd" => nil,
      "pricing_basis" => nil
    })
  end

  defp summarize(%{invalid: true}, _backend), do: unknown("invalid_usage")

  defp summarize(state, backend) do
    counts =
      cond do
        state.cumulative and is_nil(state.baseline) ->
          Map.new(@categories, &{&1, nil})

        state.cumulative ->
          Map.new(@categories, &{&1, max(state.total[&1] - Map.get(state.baseline, &1, 0), 0)})

        true ->
          state.total || sum(Map.values(state.messages))
      end

    if counts do
      {cost, basis} = estimate(counts, backend, state.cost_baseline, state.choice.model)

      usage =
        counts
        |> Map.take(@categories)
        |> Map.merge(%{"estimated_cost_usd" => cost, "pricing_basis" => basis})

      usage =
        if Map.has_key?(counts, "cumulative_cost_usd"),
          do: Map.put(usage, "cumulative_cost_usd", counts["cumulative_cost_usd"]),
          else: usage

      if state.cumulative do
        usage = Map.put(usage, "cumulative_usage", state.total)

        if is_nil(state.baseline),
          do: Map.put(usage, "unavailable_reason", "missing_baseline"),
          else: usage
      else
        usage
      end
    end
  end

  def sum([]), do: nil

  def sum(usages) do
    Map.new(@categories, fn key ->
      values = Enum.map(usages, & &1[key])
      {key, if(Enum.all?(values, &is_integer/1), do: Enum.sum(values))}
    end)
  end

  def total_cost([]), do: nil

  def total_cost(usages) do
    if Enum.all?(usages, &is_number(&1["estimated_cost_usd"])),
      do: Enum.sum(Enum.map(usages, & &1["estimated_cost_usd"]))
  end

  def record(slug, backend, state, opts \\ []) do
    if not Clay.Hosted.enabled?() do
      state =
        if backend == "codex" do
          snapshot = Clay.Agent.Codex.AppServer.usage()

          state =
            if snapshot.payer && is_nil(state.payer),
              do: put_runtime(state, %{payer: snapshot.payer}),
              else: state

          state =
            if snapshot.plan && is_nil(state.plan),
              do: put_plan(state, snapshot.plan),
              else: state

          Clay.Agent.Codex.AppServer.refresh()
          state
        else
          state
        end

      record_local(slug, backend, state, opts)
    end
  end

  defp record_local(slug, backend, state, opts) do
    usage =
      summary(state, backend) ||
        if backend == "codex" do
          unknown("missing_usage")
          |> Map.put("payer", state.payer && Atom.to_string(state.payer))
          |> Map.put("plan", row_plan(state.plan))
        end

    if usage do
      project = Projects.get!(slug)

      entry =
        Map.merge(usage, %{
          "backend" => backend,
          "model" => state.choice.model,
          "effort" => state.choice.effort,
          "session" => project.agent_sessions[backend],
          "at" => DateTime.to_iso8601(DateTime.utc_now())
        })

      Projects.update(project, agent_usage: project.agent_usage ++ [entry])

      fields =
        [text: text(entry), level: "info", usage: entry] ++
          if(is_binary(opts[:turn_id]), do: [turn_id: opts[:turn_id]], else: [])

      Chat.append(project, :status, fields)

      Clay.Observability.provider_usage(
        %{
          tenant_id: project.tenant_id,
          project_id: project.id,
          session_id: project.agent_sessions[backend]
        },
        usage,
        meter:
          Application.get_env(:clay, :role, :control) == :control and not Clay.Hosted.enabled?()
      )

      entry
    end
  end

  def text(%{"provider" => "antigravity"} = usage) do
    tokens =
      if is_integer(usage["ordinary_input"]),
        do:
          "Tokens: #{usage["ordinary_input"]} input, #{usage["cache_write"]} cache write, #{usage["cache_read"]} cache read, #{usage["output"]} output. ",
        else: "Per-turn tokens unavailable. "

    tokens <>
      if(usage["auth_method"] == "gemini-api-key",
        do: "Gemini API key.",
        else: "On your Google plan."
      )
  end

  def text(%{"provider" => "grok"} = usage) do
    label =
      if usage["model"],
        do: Catalog.label("grok", usage["model"], usage["effort"]) <> ". ",
        else: "Grok. "

    tokens =
      if is_integer(usage["ordinary_input"]),
        do:
          "Tokens: #{usage["ordinary_input"]} input, #{usage["cache_write"]} cache write, #{usage["cache_read"]} cache read, #{usage["output"]} output.",
        else: "Per-turn tokens unavailable."

    label <> tokens
  end

  def text(usage) do
    case estimate(usage) do
      nil -> line(usage)
      {label, cost} -> line(usage) <> " " <> label <> ": " <> cost
    end
  end

  @doc """
  A usage row's line: the model, the reported plan window, API-equivalent
  dollars rounded to cents, and tokens. Billed payers keep their cost line.
  `estimate/1` retains the precise figure and its pricing source.
  """
  def line(%{"provider" => "antigravity"} = usage), do: text(usage)
  def line(%{"provider" => "grok"} = usage), do: text(usage)

  def line(usage) do
    counts =
      if is_integer(usage["ordinary_input"]) do
        "Tokens: #{usage["ordinary_input"]} input, #{usage["cache_write"]} cache write, " <>
          "#{usage["cache_read"]} cache read, #{usage["output"]} output."
      else
        unavailable(usage["unavailable_reason"])
      end

    label =
      if usage["backend"],
        do: Catalog.label(usage["backend"], usage["model"], usage["effort"]) <> "."

    billed =
      case usage["payer"] do
        payer when payer in ["api_key", "clay"] -> "Estimated API cost: " <> cost(usage)
        "extra_usage" -> "Billed to Claude extra usage, estimated: " <> cost(usage)
        _ -> nil
      end

    equivalent = if value = api_equivalent(usage), do: value <> "."

    Enum.join(Enum.reject([label, plan_line(usage), equivalent, counts, billed], &is_nil/1), " ")
  end

  @doc "Compact turn-card summary. Token counts and pricing sources stay in the disclosure."
  def summary(%{"provider" => "antigravity"} = usage) do
    if usage["auth_method"] == "gemini-api-key",
      do: "Gemini API key · cost unknown",
      else: "Google plan · window unknown"
  end

  def summary(%{"provider" => "grok"}), do: "Grok · cost unknown"

  def summary(usage) do
    payer =
      case usage["payer"] do
        "plan" ->
          case usage do
            %{"plan" => %{"label" => label, "window" => window, "used_percent" => used}}
            when is_binary(label) and is_binary(window) and is_number(used) and used >= 0 and
                   used <= 1000 ->
              line = plan_line(usage) |> String.trim_trailing(".")
              if String.contains?(line, "resets "), do: line, else: line <> ", reset unknown"

            _ ->
              label =
                case usage["plan"] do
                  %{"label" => label} when is_binary(label) and label != "" -> label
                  _ -> String.trim_trailing(plan_line(Map.delete(usage, "plan")), ".")
                end

              label <> " · window unknown"
          end

        "api_key" ->
          "API key"

        "clay" ->
          "Clay allowance"

        "extra_usage" ->
          "Billed to Claude extra usage"

        _ ->
          "Payer unknown"
      end

    value = usage["estimated_cost_usd"]

    price =
      if is_number(value) and value >= 0 and value <= @max_tokens,
        do: "$" <> :erlang.float_to_binary(value * 1.0, decimals: 2),
        else: "unknown"

    estimate =
      if usage["payer"] in ["api_key", "clay", "extra_usage"],
        do: "estimated cost " <> price,
        else: "API equivalent " <> price

    payer <> " · " <> estimate
  end

  @doc "A visible API-equivalent figure rounded to cents, absent for billed or unpriced usage."
  def api_equivalent(usage) do
    value = usage["estimated_cost_usd"]

    if estimate(usage) && is_number(value) && value >= 0 && value <= @max_tokens,
      do: "API equivalent $" <> :erlang.float_to_binary(value * 1.0, decimals: 2)
  end

  @doc """
  The precise figure and pricing source, as `{label, text}`, or nil for billed
  payers. On a plan these are API-equivalent dollars, not a bill. An unknown
  payer may be either.
  """
  def estimate(%{"provider" => "antigravity"}), do: nil
  def estimate(%{"provider" => "grok"}), do: nil

  def estimate(%{"payer" => payer}) when payer in ["api_key", "clay", "extra_usage"],
    do: nil

  def estimate(usage) do
    label =
      if usage["payer"] == "plan",
        do: "API-equivalent estimate, not billed",
        else: "API-equivalent estimate"

    {label, cost(usage)}
  end

  defp cost(usage) do
    "#{format_cost(usage["estimated_cost_usd"])}." <>
      if(usage["pricing_basis"], do: " #{usage["pricing_basis"]}.", else: "")
  end

  @doc "The reported plan window, or the named plan when its window is unavailable."
  def plan_line(usage, opts \\ [])

  def plan_line(
        %{"plan" => %{"label" => label, "window" => window, "used_percent" => used} = plan} =
          usage,
        opts
      )
      when is_binary(label) and is_binary(window) and is_number(used) and used >= 0 and
             used <= 1000 do
    hide_past_reset? = Keyword.get(opts, :hide_past_reset, false)

    resets =
      with at when is_binary(at) <- plan["resets_at"],
           {:ok, at, _} <- DateTime.from_iso8601(at),
           false <- hide_past_reset? and DateTime.compare(at, DateTime.utc_now()) == :lt do
        ", resets " <> reset(at, usage["at"])
      else
        _ -> ""
      end

    "#{label} · #{window(window)} #{round(used)}% used#{resets}."
  end

  def plan_line(%{"payer" => "plan", "backend" => "claude"}, _opts), do: "On your Claude plan."
  def plan_line(%{"payer" => "plan", "backend" => "codex"}, _opts), do: "On your ChatGPT plan."
  def plan_line(%{"payer" => "plan"}, _opts), do: "On your plan."
  def plan_line(_usage, _opts), do: nil

  defp window(name) do
    if String.ends_with?(name, "window") do
      name
    else
      words =
        case name do
          "five_hour" <> scope -> ["5-hour" | scope(scope)]
          "seven_day" <> scope -> ["7-day" | scope(scope)]
          other -> String.split(other, "_", trim: true)
        end

      Enum.join(words ++ ["window"], " ")
    end
  end

  defp scope(rest), do: rest |> String.split("_", trim: true) |> Enum.map(&String.capitalize/1)

  # The server's clock is the viewer's on Clay Local, the only place rows are
  # recorded. A reset within a day of the row reads as a time.
  defp reset(at, recorded) do
    local =
      at
      |> DateTime.to_unix()
      |> :calendar.system_time_to_local_time(:second)
      |> NaiveDateTime.from_erl!()

    recorded =
      case is_binary(recorded) && DateTime.from_iso8601(recorded) do
        {:ok, recorded, _} -> recorded
        _ -> DateTime.utc_now()
      end

    if DateTime.diff(at, recorded) in 0..86_400,
      do: Calendar.strftime(local, "%H:%M"),
      else: Calendar.strftime(local, "%b %-d")
  end

  def format_cost(cost) when is_number(cost) and cost >= 0 and cost <= @max_tokens,
    do: "$" <> :erlang.float_to_binary(cost * 1.0, decimals: 6)

  def format_cost(_), do: "unavailable"

  defp estimate(%{"cumulative_cost_usd" => cost}, _backend, baseline, _model)
       when is_number(cost) and cost >= 0 and cost <= @max_tokens and
              is_number(baseline) and baseline >= 0 and baseline <= cost,
       do: {cost - baseline, "Claude Code reported estimate"}

  defp estimate(%{"cumulative_cost_usd" => _}, _backend, _baseline, _model), do: {nil, nil}

  defp estimate(%{"estimated_cost_usd" => cost}, _backend, _baseline, _model)
       when is_number(cost) and cost >= 0 and cost <= @max_tokens,
       do: {cost, "Claude Code reported estimate"}

  defp estimate(counts, backend, _baseline, model) do
    pricing = get_in(Application.get_env(:clay, :usage_pricing, %{}), [backend, model])

    case {counts["ordinary_input"], pricing} do
      {input, %{"basis" => basis, "rates" => rates}} when is_integer(input) ->
        cost = Enum.sum(Enum.map(@categories, &(counts[&1] * Map.fetch!(rates, &1))))
        {cost / 1_000_000, basis}

      {_, %{"basis" => basis}} ->
        {nil, basis}

      _ ->
        {nil, if(model, do: "No reference rates for #{model}", else: "Model unavailable")}
    end
  rescue
    ArithmeticError -> {nil, nil}
  end

  defp normalize(usage, fields) do
    counts = Map.new(fields, fn {category, key} -> {category, Map.get(usage, key, 0)} end)
    if valid_counts?(counts), do: counts
  end

  defp valid_counts?(counts) when is_map(counts) do
    Enum.all?(@categories, fn key ->
      n = counts[key]
      is_integer(n) and n >= 0 and n <= @max_tokens
    end)
  end

  defp valid_counts?(_), do: false

  defp unknown(reason) do
    @categories
    |> Map.new(&{&1, nil})
    |> Map.merge(%{
      "estimated_cost_usd" => nil,
      "pricing_basis" => nil,
      "unavailable_reason" => reason
    })
  end

  defp unavailable("invalid_usage"),
    do: "Per-turn tokens unavailable: the CLI reported invalid usage."

  defp unavailable("missing_usage"),
    do: "Per-turn tokens unavailable: the CLI did not report usage."

  defp unavailable("missing_baseline"),
    do: "Per-turn tokens unavailable: this resumed session has no saved usage baseline."

  defp unavailable(_), do: "Token usage unavailable."
end
