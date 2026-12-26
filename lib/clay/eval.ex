defmodule Clay.Eval do
  @moduledoc """
  The agent eval suite (docs/EVAL.md): runs the in-app agent through scripted
  design tasks against the running service, answers its questions by rule,
  scores each result with Clay's own checks, and writes a report to
  `eval/results/<time>/`.

  `bin/clay eval` calls `main/1` in a BEAM of its own (`mix run --no-start`),
  beside the service rather than inside it: it starts only what the Clay
  modules it uses need, spawns the agent itself, and reaches Clay's tools
  over HTTP, as the agent does.
  """

  alias Clay.Agent.{Backend, Catalog}
  alias Clay.Eval.{MCP, Report, Run, Scenario}

  @root Path.expand("../..", __DIR__)
  @switches [
    only: :string,
    backend: :string,
    lineup: :string,
    model: :string,
    reasoning_effort: :string,
    provider: :string,
    runs: :integer,
    keep: :boolean,
    parallel: :integer,
    scenarios: :string,
    help: :boolean
  ]
  @usage """
  usage: bin/clay eval [--only name,name] [--backend claude|codex|antigravity | --lineup backend[:model[:effort]],...] [--runs N] [--keep] [--parallel K] [--scenarios DIR]

    --only        run just these scenarios (priv/eval/<name>.json)
    --backend     the agent: claude (default) or codex
    --lineup      run each scenario on every backend[:model[:effort]] entry
    --model       Claude or Codex model id
    --reasoning-effort  Codex reasoning effort
    --provider    Codex provider configured in Clay's :codex_providers
    --runs        runs of each scenario (default 1)
    --keep        keep every project, not just the failed ones
    --parallel    runs at once (default 2)
    --scenarios   read scenarios from DIR instead of priv/eval
  """

  @doc "The repository root: scenario media paths and eval/results are relative to it."
  def root, do: @root

  @doc """
  `bin/clay eval`: prints the table when done and exits 0 only when every run
  passed (1 when one failed, 2 when the eval couldn't run).
  """
  def main(argv) do
    with {:ok, opts} <- parse(argv),
         :ok <- start(),
         {:ok, %{summary: summary, dir: dir, passed?: passed?}} <- run(opts) do
      IO.puts("\n" <> summary)
      IO.puts("Report: #{Path.join(dir, "report.md")}")
      unless passed?, do: exit({:shutdown, 1})
    else
      :help ->
        IO.puts(@usage)

      {:error, msg} ->
        IO.puts(:stderr, msg)
        exit({:shutdown, 2})
    end
  end

  @doc "Checks CLI options before any project or agent starts."
  def parse(argv) do
    case OptionParser.parse(argv, strict: @switches) do
      {opts, [], []} ->
        cond do
          opts[:help] ->
            :help

          opts[:lineup] && Enum.any?([:backend, :model, :reasoning_effort, :provider], &opts[&1]) ->
            {:error,
             "--lineup cannot be combined with --backend, --model, --reasoning-effort or --provider"}

          opts[:backend] not in [nil | Backend.names()] ->
            {:error, "unknown or unavailable --backend\n\n" <> @usage}

          opts[:provider] &&
              not Map.has_key?(Application.get_env(:clay, :codex_providers, %{}), opts[:provider]) ->
            {:error, "unknown Codex provider: #{opts[:provider]}"}

          Enum.any?([:reasoning_effort, :provider], &opts[&1]) and
              opts[:backend] != "codex" ->
            {:error, "--reasoning-effort and --provider require --backend codex"}

          (opts[:runs] || 1) < 1 or (opts[:parallel] || 1) < 1 ->
            {:error, "--runs and --parallel start at 1\n\n" <> @usage}

          true ->
            opts = Keyword.update(opts, :only, nil, &String.split(&1, ~r/\s*,\s*/, trim: true))

            with {:ok, lineup} <- parse_lineup(opts[:lineup]) do
              {:ok, Keyword.put(opts, :lineup, lineup)}
            end
        end

      {_opts, args, invalid} ->
        bad = Enum.map(invalid, &elem(&1, 0)) ++ args
        {:error, "unexpected #{Enum.join(bad, " ")}\n\n" <> @usage}
    end
  end

  defp parse_lineup(nil), do: {:ok, nil}

  defp parse_lineup(text) when is_binary(text) do
    text
    |> String.split(",")
    |> Enum.reduce_while({:ok, []}, fn entry, {:ok, entries} ->
      parts = entry |> String.trim() |> String.split(":")
      [backend | choice] = parts
      [model, effort] = Enum.take(choice ++ [nil, nil], 2)

      cond do
        length(parts) > 3 or Enum.any?(parts, &(&1 == "")) ->
          {:halt,
           {:error, "Malformed lineup entry #{inspect(entry)}. Use backend[:model[:effort]]."}}

        backend not in ~w(claude codex antigravity) ->
          {:halt, {:error, "Unknown lineup backend #{inspect(backend)}."}}

        backend != "antigravity" and backend not in Backend.names() ->
          {:halt, {:error, "Lineup backend #{backend} is unavailable in this deployment."}}

        true ->
          case Catalog.validate(backend, model, effort) do
            {:ok, settings} ->
              id = Enum.join(parts, ":")
              entry = %{"id" => id, "backend" => backend, "settings" => settings}

              if Enum.any?(entries, &(&1["id"] == id)),
                do: {:halt, {:error, "Duplicate lineup entry #{id}. Use --runs to repeat it."}},
                else: {:cont, {:ok, entries ++ [entry]}}

            {:error, reason} ->
              {:halt, {:error, "Lineup #{entry}: #{reason}"}}
          end
      end
    end)
  end

  # Parsed CLI options and programmatic callers use the same validation.
  defp parse_lineup(entries) when is_list(entries) do
    if Enum.all?(entries, &is_map/1) do
      parse_lineup(Enum.map_join(entries, ",", &Map.get(&1, "id", "")))
    else
      {:error, "--lineup must be backend[:model[:effort]],..."}
    end
  end

  defp parse_lineup(_), do: {:error, "--lineup must be backend[:model[:effort]],..."}

  # What the Clay modules the eval calls need, without the rest of the app:
  # the chat broadcasts on PubSub, the agent's MCP URL comes from the
  # endpoint's config, which the endpoint serves without its web server, and
  # the repo supplies account ownership. History.settle/0 (before a passed run's project is deleted) asks
  # Clay.ThumbSup for the thumbnails it waits on. The undo check restores a
  # revision, which History.restore/2 runs in a Clay.TaskSup task, and the render
  # after it asks Clay.AgentRegistry whether a turn is running. The plugin
  # catalog puts the library plugins on OPENSCADPATH for the renders the scorer
  # makes.
  defp start do
    Logger.configure(level: :info)
    {:ok, _} = Application.ensure_all_started([:req, :phoenix, :ecto_sql])

    children = [
      Clay.Repo,
      {Phoenix.PubSub, name: Clay.PubSub},
      {Task.Supervisor, name: Clay.TaskSup},
      {ClayWeb.Endpoint, server: false},
      {Task.Supervisor, name: Clay.ThumbSup},
      {Registry, keys: :unique, name: Clay.AgentRegistry},
      Clay.Export.PrintJob,
      Clay.Plugins.Registry
    ]

    case Supervisor.start_link(children, strategy: :one_for_one) do
      {:ok, _pid} -> :ok
      {:error, reason} -> {:error, "couldn't start: #{inspect(reason)}"}
    end
  end

  @doc """
  Runs the eval and writes its report. Options: `:only`, `:backend`, `:runs`,
  `:keep` and `:parallel` as on the command line, `:scenarios` (a directory),
  and for tests `:results` (instead of eval/results) and `:mcp` (a function
  `(project, tool, args)` instead of HTTP to the service, which then isn't
  pinged).
  """
  @spec run(keyword()) :: {:ok, map()} | {:error, String.t()}
  def run(opts) do
    with {:ok, lineup} <- parse_lineup(opts[:lineup]),
         :ok <- allow_backends(lineup, opts[:backend]) do
      opts = Keyword.put(opts, :lineup, lineup)
      run_allowed(opts)
    end
  end

  defp allow_backends(nil, backend), do: backend_allowed(backend)

  defp allow_backends(entries, _backend) do
    Enum.reduce_while(entries, :ok, fn entry, :ok ->
      case backend_allowed(entry["backend"]) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  def backend_allowed("antigravity") do
    if Clay.Agent.Antigravity.Setup.available?() and
         Clay.Agent.Antigravity.Setup.method() == "gemini-api-key",
       do: :ok,
       else:
         {:error,
          "Antigravity batch eval requires a Gemini API key. Personal Google sign-in is for interactive use. Open /settings/antigravity."}
  end

  def backend_allowed(_), do: :ok

  defp run_allowed(opts) do
    original = Application.get_env(:clay, :codex_config, %{})
    original_claude = Application.fetch_env(:clay, :claude_model)

    cond do
      opts[:lineup] ->
        # This BEAM belongs to the batch. All concurrent jobs use persisted project
        # settings, with no per-job application configuration changes.
        Application.delete_env(:clay, :claude_model)

        Application.put_env(:clay, :codex_config, %{})

      opts[:backend] == "codex" ->
        configure_codex(opts)

      opts[:model] ->
        Application.put_env(:clay, :claude_model, opts[:model])

      true ->
        :ok
    end

    try do
      run_configured(opts)
    after
      Application.put_env(:clay, :codex_config, original)

      case original_claude do
        {:ok, model} -> Application.put_env(:clay, :claude_model, model)
        :error -> Application.delete_env(:clay, :claude_model)
      end
    end
  end

  defp run_configured(opts) do
    {:ok, _} = Application.ensure_all_started(:req)
    dir = opts[:scenarios] || Application.app_dir(:clay, "priv/eval")

    with {:ok, scenarios} <- Scenario.load_all(dir, opts[:only], @root),
         :ok <- if(opts[:mcp], do: :ok, else: MCP.ping()) do
      stamp = Calendar.strftime(NaiveDateTime.local_now(), "%Y%m%d_%H%M%S")
      out = Path.join(opts[:results] || Path.join(@root, "eval/results"), stamp)
      backend = opts[:backend] || "claude"
      runs = opts[:runs] || 1
      started = DateTime.utc_now()

      entries = opts[:lineup] || [%{"backend" => backend, "settings" => %{}}]

      jobs =
        for scenario <- scenarios,
            {entry, i} <- Enum.with_index(entries, 1),
            n <- 1..runs,
            do: {scenario, entry, i, n}

      IO.puts(
        "Eval #{stamp}: #{length(jobs)} run#{if length(jobs) != 1, do: "s"} on #{if opts[:lineup], do: "lineup", else: backend}, #{opts[:parallel] || 2} at a time."
      )

      results =
        jobs
        |> Task.async_stream(
          fn {scenario, entry, i, n} ->
            slug =
              "zt_eval_#{scenario.name}_#{stamp}#{if opts[:lineup], do: "_e#{i}"}#{if runs > 1, do: "_#{n}"}"

            tag = "#{scenario.name} #{entry["id"]} ##{n}"

            result =
              Run.run(scenario, n,
                slug: slug,
                backend: entry["backend"],
                agent_settings: %{entry["backend"] => entry["settings"]},
                lineup_entry: entry["id"],
                mcp: opts[:mcp] || (&MCP.call/3),
                out: out,
                keep: opts[:keep] || false,
                log: &IO.puts("[#{tag}] #{&1}")
              )

            IO.puts(
              "[#{tag}] #{if result["passed"], do: "passed", else: "FAILED"}#{kept(result)}"
            )

            result
          end,
          max_concurrency: opts[:parallel] || 2,
          timeout: :infinity,
          ordered: true
        )
        |> Enum.map(fn {:ok, result} -> result end)

      finished = DateTime.utc_now()

      meta = %{
        "stamp" => stamp,
        "backend" => if(opts[:lineup], do: "lineup", else: backend),
        "lineup" => opts[:lineup],
        "claude_model" => Application.get_env(:clay, :claude_model),
        "codex_config" =>
          Application.get_env(:clay, :codex_config, %{})
          |> Map.take(~w(model model_reasoning_effort model_provider)),
        "started" => DateTime.to_iso8601(started),
        "finished" => DateTime.to_iso8601(finished),
        "minutes" => Float.round(DateTime.diff(finished, started) / 60, 1),
        "scenarios" => dir
      }

      summary = Report.write(out, meta, results)

      {:ok,
       %{dir: out, runs: results, summary: summary, passed?: Enum.all?(results, & &1["passed"])}}
    end
  end

  defp configure_codex(opts) do
    config = Application.get_env(:clay, :codex_config, %{})

    config =
      Enum.reduce([model: "model", reasoning_effort: "model_reasoning_effort"], config, fn
        {option, key}, acc -> if opts[option], do: Map.put(acc, key, opts[option]), else: acc
      end)

    config =
      if provider = opts[:provider] do
        fields = Application.fetch_env!(:clay, :codex_providers) |> Map.fetch!(provider)

        Enum.reduce(fields, Map.put(config, "model_provider", provider), fn {key, value}, acc ->
          Map.put(acc, "model_providers.#{provider}.#{key}", value)
        end)
      else
        config
      end

    Application.put_env(:clay, :codex_config, config)
  end

  defp kept(%{"kept" => dir}) when is_binary(dir), do: ", kept in #{dir}"
  defp kept(_result), do: ""
end
