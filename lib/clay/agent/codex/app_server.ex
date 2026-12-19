defmodule Clay.Agent.Codex.AppServer do
  @moduledoc "Local account/catalog probe and the newline framing shared with Codex turns."
  use GenServer

  @ttl :timer.minutes(3)
  @timeout 10_000

  def start_link(_opts), do: GenServer.start_link(__MODULE__, %{}, name: __MODULE__)

  @impl true
  def init(_opts), do: {:ok, %{cache: %{}, pending: %{}}, {:continue, :warm}}

  @impl true
  def handle_continue(:warm, state) do
    {:noreply, if(available?(), do: start_probe(state, home()), else: state)}
  end

  def get do
    if available?(), do: call({:get, home()}), else: {:error, :unavailable}
  end

  def refresh do
    if available?(), do: GenServer.cast(__MODULE__, {:refresh, home()})
    :ok
  end

  defp available?, do: not Clay.Hosted.enabled?() and not Clay.Local.enabled?()
  defp home, do: System.get_env("CODEX_HOME") || Path.expand("~/.codex")

  defp call(request) do
    GenServer.call(__MODULE__, request, 1_000)
  catch
    :exit, _ -> {:error, :timeout}
  end

  @impl true
  def handle_call({:get, home}, _from, state) do
    now = System.monotonic_time(:millisecond)

    {result, state} =
      case state.cache[home] do
        {expires, result} when expires > now -> {result, state}
        {_expires, result} -> {result, start_probe(state, home)}
        nil -> {{:error, :pending}, start_probe(state, home)}
      end

    {:reply, result, state}
  end

  @impl true
  def handle_cast({:refresh, home}, state), do: {:noreply, start_probe(state, home)}

  defp start_probe(state, home) do
    if Enum.any?(state.pending, fn {_ref, pending_home} -> pending_home == home end) do
      state
    else
      probe_fun = Application.get_env(:clay, :codex_app_server_probe, &probe/1)
      task = Task.Supervisor.async_nolink(Clay.TaskSup, fn -> probe_fun.(home: home) end)
      put_in(state.pending[task.ref], home)
    end
  end

  @impl true
  def handle_info({ref, result}, state) when is_reference(ref) do
    case Map.pop(state.pending, ref) do
      {nil, _} ->
        {:noreply, state}

      {home, pending} ->
        Process.demonitor(ref, [:flush])
        finish_probe(state, pending, home, result)
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case Map.pop(state.pending, ref) do
      {nil, _} -> {:noreply, state}
      {home, pending} -> finish_probe(state, pending, home, {:error, :probe_failed})
    end
  end

  defp finish_probe(state, pending, home, result) do
    cache =
      Map.put(
        state.cache,
        home,
        {System.monotonic_time(:millisecond) +
           Application.get_env(:clay, :codex_app_server_ttl, @ttl), result}
      )

    Phoenix.PubSub.broadcast(Clay.PubSub, "codex:account", {:codex_probe, home})
    {:noreply, %{state | cache: cache, pending: pending}}
  end

  @doc "The last cached payer and plan window, without waiting for a refresh."
  def usage do
    case get() do
      {:ok, %{account: %{"type" => "chatgpt"}, limits: limits}} ->
        %{payer: :plan, plan: plan_window(limits)}

      {:ok, %{account: %{"type" => "apiKey"}}} ->
        %{payer: :api_key, plan: nil}

      _ ->
        %{payer: nil, plan: nil}
    end
  end

  def plan, do: usage().plan

  @doc false
  def plan_window(limits) when is_map(limits) do
    windows =
      [limits["primary"], limits["secondary"]]
      |> Enum.filter(fn
        %{"usedPercent" => used, "windowDurationMins" => minutes}
        when is_number(used) and used >= 0 and used <= 100 and is_integer(minutes) and
               minutes > 0 ->
          true

        _ ->
          false
      end)

    window = Enum.find(windows, &(&1["windowDurationMins"] == 10080)) || List.first(windows)

    if window do
      minutes = window["windowDurationMins"]

      reset =
        case window["resetsAt"] do
          seconds when is_integer(seconds) ->
            case DateTime.from_unix(seconds) do
              {:ok, date} -> date
              _ -> nil
            end

          _ ->
            nil
        end

      label =
        cond do
          minutes == 10080 -> "weekly"
          minutes == 300 -> "five-hour"
          true -> "#{minutes}-minute"
        end

      %{
        source: "codex",
        label: "ChatGPT plan",
        window: label,
        used_percent: window["usedPercent"],
        resets_at: reset
      }
    end
  end

  def plan_window(_), do: nil

  def account_label do
    case get() do
      {:error, :pending} ->
        "Checking sign-in…"

      {:ok, %{account: nil}} ->
        "Signed out. Run codex login in a terminal."

      {:ok, %{account: %{"type" => "chatgpt"} = account}} ->
        case clean_plan_type(account["planType"]) do
          nil -> "ChatGPT"
          plan -> "ChatGPT · " <> plan
        end

      {:ok, %{account: %{"type" => "apiKey"}}} ->
        "API key"

      _ ->
        "Codex sign-in unavailable"
    end
  end

  defp clean_plan_type(type) when is_binary(type) do
    cond do
      type in ~w(free plus pro team enterprise edu) -> type
      String.contains?(type, "business") -> "Business"
      String.contains?(type, "enterprise") -> "Enterprise"
      String.contains?(type, "team") -> "Team"
      String.contains?(type, "pro") -> "Pro"
      String.contains?(type, "plus") -> "Plus"
      String.contains?(type, "_") -> nil
      true -> type
    end
  end

  defp clean_plan_type(_), do: nil

  @doc false
  def probe(opts \\ []) do
    binary =
      Keyword.get(
        opts,
        :binary,
        Application.get_env(:clay, :codex_app_server_binary, System.find_executable("codex"))
      )

    timeout = Keyword.get(opts, :timeout, @timeout)
    home = Keyword.get(opts, :home, home())

    if not is_binary(binary) or not File.regular?(binary) do
      {:error, :missing_binary}
    else
      case open_port(binary, home) do
        {:error, :launch_failed} ->
          {:error, :launch_failed}

        {:ok, port} ->
          deadline = System.monotonic_time(:millisecond) + timeout

          try do
            with {:ok, _} <-
                   request(
                     port,
                     1,
                     "initialize",
                     initialize().params,
                     deadline
                   ),
                 true <- send_frame(port, %{method: "initialized"}),
                 {:ok, account} <-
                   request(port, 2, "account/read", %{refreshToken: false}, deadline),
                 {:ok, limits} <- rate_limits(port, deadline),
                 {:ok, models} <- request(port, 4, "model/list", %{}, deadline) do
              {:ok, %{account: account["account"], limits: limits, models: models["data"]}}
            else
              {:error, _} = error ->
                terminate(port)
                error

              _ ->
                terminate(port)
                {:error, :invalid_response}
            end
          after
            Clay.Process.close(port)
          end
      end
    end
  end

  defp open_port(binary, home) do
    port =
      Port.open({:spawn_executable, binary}, [
        :binary,
        :exit_status,
        {:line, 1_048_576},
        args: ["app-server"],
        env: [{~c"CODEX_HOME", String.to_charlist(home)}]
      ])

    {:ok, port}
  rescue
    ErlangError -> {:error, :launch_failed}
  end

  defp rate_limits(port, deadline) do
    case request(port, 3, "account/rateLimits/read", %{excludeResetCreditDetails: true}, deadline) do
      {:ok, limits} -> {:ok, limits["rateLimits"]}
      {:error, :server_error} -> {:ok, nil}
      error -> error
    end
  end

  defp terminate(port) do
    Clay.Process.terminate(port)
  rescue
    ErlangError -> :ok
  end

  defp request(port, id, method, params, deadline) do
    if send_frame(port, %{id: id, method: method, params: params}),
      do: receive_frame(port, id, deadline),
      else: {:error, :closed}
  end

  @doc false
  def initialize do
    %{
      id: 1,
      method: "initialize",
      params: %{
        clientInfo: %{name: "Clay", version: to_string(Application.spec(:clay, :vsn))},
        capabilities: %{experimentalApi: false}
      }
    }
  end

  @doc false
  def encode(frame), do: [Jason.encode!(frame), ?\n]

  @doc false
  def unsupported(id), do: %{id: id, error: %{code: -32601, message: "Unsupported request"}}

  defp send_frame(port, frame) do
    Port.command(port, encode(frame))
  rescue
    ArgumentError -> false
  end

  defp receive_frame(port, id, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:data, {:eol, line}}} ->
        case Jason.decode(line) do
          {:ok, %{"id" => ^id, "result" => result}} when is_map(result) ->
            {:ok, result}

          {:ok, %{"id" => ^id, "error" => _}} ->
            {:error, :server_error}

          {:ok, %{"id" => request_id, "method" => _}} ->
            send_frame(port, unsupported(request_id))

            receive_frame(port, id, deadline)

          _ ->
            receive_frame(port, id, deadline)
        end

      {^port, {:data, {:noeol, _}}} ->
        {:error, :frame_too_large}

      {^port, {:exit_status, _}} ->
        {:error, :closed}
    after
      remaining -> {:error, :timeout}
    end
  end
end
