defmodule Clay.Agent.Grok.Catalog do
  @moduledoc "Cached live model discovery for the local Grok ACP CLI (`grok agent stdio`)."
  use GenServer

  @ttl :timer.minutes(3)
  @timeout 30_000
  @efforts ~w(low medium high xhigh)

  @fallback [
    %{
      id: "grok-4.7",
      label: "Grok 4.7",
      efforts: ~w(low medium high xhigh),
      default_effort: "high",
      provider_default: true
    },
    %{
      id: "grok-4.7-build-fast",
      label: "Grok 4.7 Fast",
      efforts: ~w(low medium high xhigh),
      default_effort: "high",
      provider_default: false
    },
    %{
      id: "grok-4.6",
      label: "Grok 4.6",
      efforts: ~w(low medium high xhigh),
      default_effort: "high",
      provider_default: false
    },
    %{
      id: "grok-4.5",
      label: "Grok 4.5",
      efforts: ~w(low medium high),
      default_effort: "high",
      provider_default: false
    }
  ]

  def start_link(_opts), do: GenServer.start_link(__MODULE__, %{}, name: __MODULE__)

  @impl true
  def init(_opts), do: {:ok, %{cache: %{}, pending: %{}}, {:continue, :warm}}

  @impl true
  def handle_continue(:warm, state) do
    {:noreply, if(Clay.Agent.Grok.available?(), do: start_probe(state, cache_key()), else: state)}
  end

  @doc "The models Grok offers: discovered from `initialize`, else the static fallback."
  def models do
    with {:ok, [_ | _] = rows} <- get() do
      rows
    else
      _ -> @fallback
    end
  end

  def fallback, do: @fallback

  def get do
    if Clay.Agent.Grok.available?(),
      do: call({:get, cache_key()}),
      else: {:error, :unavailable}
  end

  def refresh do
    if Clay.Agent.Grok.available?(), do: GenServer.cast(__MODULE__, {:refresh, cache_key()})
    :ok
  end

  defp cache_key, do: {Clay.Agent.Grok.executable(), System.get_env("GROK_HOME") || ""}

  defp call(request) do
    GenServer.call(__MODULE__, request, 1_000)
  catch
    :exit, _ -> {:error, :timeout}
  end

  @impl true
  def handle_call({:get, key}, _from, state) do
    now = System.monotonic_time(:millisecond)

    {result, state} =
      case state.cache[key] do
        {expires, result} when expires > now -> {result, state}
        {_expires, result} -> {result, start_probe(state, key)}
        nil -> {{:error, :pending}, start_probe(state, key)}
      end

    {:reply, result, state}
  end

  @impl true
  def handle_cast({:refresh, key}, state), do: {:noreply, start_probe(state, key)}

  defp start_probe(state, key) do
    if Enum.any?(state.pending, fn {_ref, pending_key} -> pending_key == key end) do
      state
    else
      probe_fun = Application.get_env(:clay, :grok_catalog_probe, &probe/1)

      if is_function(probe_fun, 1) do
        task = Task.Supervisor.async_nolink(Clay.TaskSup, fn -> probe_fun.(key: key) end)
        put_in(state.pending[task.ref], key)
      else
        state
      end
    end
  end

  @impl true
  def handle_info({ref, result}, state) when is_reference(ref) do
    case Map.pop(state.pending, ref) do
      {nil, _} ->
        {:noreply, state}

      {key, pending} ->
        Process.demonitor(ref, [:flush])
        finish_probe(state, pending, key, result)
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case Map.pop(state.pending, ref) do
      {nil, _} -> {:noreply, state}
      {key, pending} -> finish_probe(state, pending, key, {:error, :probe_failed})
    end
  end

  defp finish_probe(state, pending, key, result) do
    ttl = Application.get_env(:clay, :grok_catalog_ttl, @ttl)
    cache = Map.put(state.cache, key, {System.monotonic_time(:millisecond) + ttl, result})
    broadcast_updated()
    {:noreply, %{state | cache: cache, pending: pending}}
  end

  defp broadcast_updated do
    Phoenix.PubSub.broadcast(Clay.PubSub, "agent:catalog", {:catalog_updated, "grok"})
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  @doc false
  def probe(opts \\ []) do
    binary = Keyword.get(opts, :binary, Clay.Agent.Grok.executable())
    timeout = Keyword.get(opts, :timeout, @timeout)

    if not is_binary(binary) or not File.regular?(binary) do
      {:error, :missing_binary}
    else
      payload = %{
        "provider" => "grok",
        "operation" => "initialize",
        "binary" => binary,
        "args" => ["agent", "stdio"],
        "cwd" => System.tmp_dir!(),
        "version" => to_string(Application.spec(:clay, :vsn) || "0.1.0")
      }

      exe = System.find_executable("elixir") || "elixir"

      args = [
        "-pa",
        Application.app_dir(:clay, "ebin"),
        Application.app_dir(:clay, "priv/agent/acp_turn.exs"),
        Jason.encode!(payload)
      ]

      port =
        Clay.Process.open(exe, args,
          line: Clay.Process.agent_line(),
          timeout: timeout
        )

      try do
        collect_initialize(port, timeout)
      after
        Clay.Process.stop(port)
      end
    end
  rescue
    _ -> {:error, :launch_failed}
  end

  defp collect_initialize(port, timeout) do
    receive do
      {^port, {:data, {:eol, line}}} ->
        case Jason.decode(line) do
          {:ok, %{"type" => "clay.initialize", "result" => %{} = result}} ->
            case parse_initialize(result) do
              [_ | _] = rows -> {:ok, rows}
              [] -> {:error, :empty_catalog}
            end

          {:ok, %{"type" => "clay.done", "error" => error}} when is_binary(error) ->
            {:error, error}

          _ ->
            collect_initialize(port, timeout)
        end

      {^port, {:exit_status, _}} ->
        {:error, :closed}
    after
      timeout -> {:error, :timeout}
    end
  end

  @doc "Extract normalized catalog rows from a Grok ACP `initialize` result."
  def parse_initialize(%{"_meta" => %{"modelState" => %{} = state}}) do
    current = state["currentModelId"]
    rows = if is_list(state["availableModels"]), do: state["availableModels"], else: []

    rows
    |> Enum.flat_map(fn
      %{"modelId" => id} = row when is_binary(id) ->
        if safe_id?(id) do
          meta = if is_map(row["_meta"]), do: row["_meta"], else: %{}
          efforts = parse_efforts(meta)

          default_effort =
            cond do
              meta["reasoningEffort"] in efforts ->
                meta["reasoningEffort"]

              is_list(meta["reasoningEfforts"]) ->
                Enum.find_value(meta["reasoningEfforts"], fn
                  %{"default" => true, "value" => value} when value in @efforts -> value
                  %{"default" => true, "id" => value} when value in @efforts -> value
                  _ -> nil
                end)

              true ->
                nil
            end

          label =
            if is_binary(row["name"]) and String.trim(row["name"]) != "",
              do: String.trim(row["name"]),
              else: id

          [
            %{
              id: id,
              label: label,
              efforts: efforts,
              default_effort: default_effort,
              provider_default: id == current
            }
          ]
        else
          []
        end

      _ ->
        []
    end)
    |> Enum.uniq_by(& &1.id)
  end

  def parse_initialize(_), do: []

  defp parse_efforts(%{"reasoningEfforts" => list}) when is_list(list) do
    values =
      list
      |> Enum.flat_map(fn
        %{"value" => value} when value in @efforts -> [value]
        %{"id" => value} when value in @efforts -> [value]
        value when value in @efforts -> [value]
        _ -> []
      end)
      |> Enum.uniq()

    # Keep lowest-to-highest ordering consistent with Clay's segmented effort control.
    Enum.filter(@efforts, &(&1 in values))
  end

  defp parse_efforts(%{"supportsReasoningEffort" => false}), do: []
  defp parse_efforts(_), do: ~w(low medium high)

  defp safe_id?(id), do: is_binary(id) and id =~ ~r/\A[A-Za-z0-9][A-Za-z0-9_.:-]{0,127}\z/
end
