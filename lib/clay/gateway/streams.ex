defmodule Clay.Gateway.Streams do
  @moduledoc "Owns model streams until settlement. Draining closes admission before waiting for all owners."
  use GenServer, restart: :temporary

  alias Clay.Gateway.HeldBody

  @request_policy_fields ~w(payer model max_request_credits)

  # Request body bytes being read, or held until upstream has sent them and
  # screening is done with them (Clay.Gateway.HeldBody). Bodies over 1 MiB may not
  # take the last quarter, so picture-heavy streams cannot starve ordinary
  # requests, and one that does not fit waits for room behind earlier ones, since
  # hosted Codex ends its turn on a 503. The gateway's t3a.nano has an estimated
  # 40-120 MiB above the release's idle footprint, and a full budget peaked 75-94
  # MiB above idle. Because that headroom is an estimate, a body over 1 MiB is also
  # refused when BEAM memory plus the measured peak, about six times the size, of
  # it and every other body over 1 MiB being read or held would pass the configured
  # ceiling. One that waits is refused at once only if its own peak would pass it,
  # and checked beside the others once room frees.
  @max_body_bytes 12 * 1_048_576
  @ordinary_body 1_048_576
  @body_peak 6
  # Codex gives up on a request about 30 s after sending it, and the wait comes
  # before reading the body, the TPM queue and the provider's first byte. The
  # `:body_wait` option may only shorten it, so `admit/5`'s call outlasts it.
  @body_wait to_timeout(second: 10)

  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "Starts a stream for an already committed reservation. The caller may disconnect without cancelling it."
  def start_stream(capability, reservation, upstream, server \\ __MODULE__) do
    result = call(server, {:start, capability, reservation, upstream})
    if match?({:error, _}, result), do: Clay.Observability.rejection(elem(result, 1), reservation)
    result
  end

  @doc """
  Authenticates and acquires a bounded body-reading slot before consuming request
  data. The slot reserves `bytes` of the shared body budget; the caller must not
  read more than that. A length over the body cap is refused once authenticated
  and within the session's model rate, whether or not the budget has room. A
  body over 1 MiB that does not fit waits for room behind earlier ones, up to
  the manager's `:body_wait` (10 s). A request whose session's request in flight
  has answered its client waits within the same bound for it to finish; any
  other overlap is refused `:request_in_flight`.
  """
  def admit(token, peer, client, bytes, server \\ __MODULE__) do
    with {:ok, session} <- Clay.Gateway.RunnerAuth.verify(token, peer),
         :ok <- Clay.Gateway.Limits.check(session["session_id"], :model),
         :ok <-
           if(bytes <= Clay.Gateway.Body.max_bytes(), do: :ok, else: {:error, :body_too_large}),
         do:
           call(
             server,
             {:admit, token, peer, session, client, bytes},
             @body_wait + to_timeout(second: 10)
           )
  end

  @doc """
  Starts a stream from a locally validated body under its admission lease. The
  cost carries the hold in credits, the counted input tokens and the request
  body's size, which stays allocated until upstream has sent the body and
  screening is done with it, or the stream settles.
  """
  def submit(lease, body, %{credits: _, input_tokens: _, bytes: _} = cost, server \\ __MODULE__),
    do: call(server, {:submit, lease, body, cost}, to_timeout(second: 30))

  @doc "Frees an admission slot. It is free once this returns, so a client answered after it may retry at once."
  def release(lease, server \\ __MODULE__), do: call(server, {:release, lease})

  @doc """
  Cuts the session's model request once its worker has stopped the agent that
  sent it: a body still waiting for room or being read is dropped, a request
  still waiting for the TPM budget leaves the queue while the tenant's withdraw
  allowance lasts, and the stream's owner ends its upstream and settles
  (`Clay.Gateway.Stream`).
  Returns the owners, which exit once settled.
  """
  def cancel(token, peer, server \\ __MODULE__) do
    with {:ok, session} <- Clay.Gateway.RunnerAuth.verify(token, peer),
         :ok <- Clay.Gateway.Limits.check(session["session_id"], :model),
         {:ok, owners} <- call(server, {:cancel, session["session_id"]}) do
      for %{budgeted?: true, pid: owner} <- owners, do: withdraw(owner, session["tenant_id"])
      {:ok, Enum.map(owners, & &1.pid)}
    end
  end

  # A request taken out of the TPM queue settles zero, though Clay has already
  # paid to screen it, so only such a withdraw draws on the tenant's allowance.
  # Past it, the request keeps its place and is paced by the budget. A grant that
  # lands between the check and the withdraw costs one withdrawal for nothing.
  defp withdraw(owner, tenant_id) do
    if Clay.Gateway.TPMBudget.queued?(owner) and
         Clay.Gateway.Limits.check(tenant_id, :withdraw) == :ok,
       do: Clay.Gateway.TPMBudget.withdraw(owner)
  end

  def accepting?(server \\ __MODULE__), do: call(server, :accepting?) == true

  @doc "Stops admission and waits for settlement. An error must prevent an operator restart."
  def drain(server \\ __MODULE__) do
    with :ok <- call(server, :begin_drain),
         :ok <- Clay.Gateway.Drain.drain(),
         do: call(server, :drain, :infinity)
  end

  @doc "Closes admission and drains both supervised stream owners and deployment leases."
  def drain_all do
    with :ok <- call(__MODULE__, :begin_drain),
         :ok <- Clay.Gateway.Drain.drain(),
         do: drain()
  end

  @doc "Resumes both trackers after a refused deployment or rollback, unless settlement failed."
  def resume, do: call(__MODULE__, :resume)

  @doc "Drains successfully before asking OTP to stop. Failed drains leave the application running."
  def stop(application \\ :clay) do
    with :ok <- drain_all(), do: Application.stop(application)
  end

  @doc "Returns retained reservations and settlement outcomes for operator recovery."
  def unsettled(server \\ __MODULE__), do: call(server, :unsettled)

  defp call(server, message, timeout \\ to_timeout(second: 5)) do
    GenServer.call(server, message, timeout)
  catch
    :exit, _ -> {:error, :recovery_required}
  end

  @impl GenServer
  def init(opts) do
    max_body_bytes = Keyword.get(opts, :max_body_bytes, @max_body_bytes)
    ordinary_reserve = div(max_body_bytes, 4)
    body_wait = Keyword.get(opts, :body_wait, @body_wait)

    cond do
      max_body_bytes - ordinary_reserve < Clay.Gateway.Body.max_bytes() ->
        {:stop, {:body_budget_below_cap, max_body_bytes}}

      body_wait > @body_wait ->
        {:stop, {:body_wait_above, @body_wait}}

      true ->
        init_state(opts, max_body_bytes, ordinary_reserve, body_wait)
    end
  end

  defp init_state(opts, max_body_bytes, ordinary_reserve, body_wait) do
    {:ok,
     %{
       draining?: false,
       tasks: %{},
       pending: %{},
       max_pending: Keyword.get(opts, :max_pending, 4),
       lease_ttl: Keyword.get(opts, :lease_ttl, to_timeout(second: 10)),
       held: %{},
       bodies: %{},
       queue: :queue.new(),
       followers: %{},
       body_wait: body_wait,
       max_body_bytes: max_body_bytes,
       ordinary_reserve: ordinary_reserve,
       memory_ceiling:
         Keyword.get_lazy(opts, :memory_ceiling, fn ->
           Application.get_env(:clay, :gateway_memory_ceiling)
         end),
       waiters: [],
       failures: %{},
       supervisor: Keyword.get(opts, :supervisor, Clay.Gateway.StreamSupervisor),
       timeout: Keyword.get(opts, :timeout, to_timeout(minute: 10))
     }}
  end

  @impl GenServer
  def handle_call(:accepting?, _from, state), do: {:reply, admission(state) == :ok, state}

  def handle_call(:begin_drain, _from, state), do: {:reply, verdict(state), begin_drain(state)}

  def handle_call(:resume, _from, %{failures: failures, waiters: []} = state)
      when map_size(failures) == 0 do
    case Clay.Gateway.Drain.resume() do
      :ok -> {:reply, :ok, %{state | draining?: false}}
      error -> {:reply, error, state}
    end
  end

  def handle_call(:resume, _from, state) do
    error = if map_size(state.failures) > 0, do: :settlement_failed, else: :already_draining
    {:reply, {:error, error}, state}
  end

  def handle_call(:unsettled, _from, state), do: {:reply, Map.values(state.failures), state}

  def handle_call({:admit, token, peer, session, client, bytes}, {client, _} = from, state) do
    request = %{
      token: token,
      peer: peer,
      session: session,
      client: client,
      capability: session["session_id"],
      bytes: bytes
    }

    with :ok <- admission(state) do
      case busy(state, request.capability) do
        :free -> admit_body(state, request, from, state.body_wait)
        :answered -> {:noreply, follow(state, request, from)}
        :busy -> {:reply, {:error, :request_in_flight}, state}
      end
    else
      error -> {:reply, error, state}
    end
  end

  def handle_call({:release, ref}, _from, state),
    do: {:reply, :ok, state |> release_pending(ref) |> serve()}

  # The body was copied into this mostly idle process's heap by the call, and its
  # binaries stay allocated until the next collection. Hibernating collects now.
  def handle_call({:submit, ref, body, cost}, {client, _}, state) do
    {reply, state} = submit(ref, body, cost, client, state)
    {:reply, reply, serve(state), :hibernate}
  end

  def handle_call({:start, capability, reservation, upstream}, _from, state) do
    admission = admission(state)

    cond do
      admission != :ok ->
        {:reply, admission, state}

      busy?(state, capability) ->
        {:reply, {:error, :request_in_flight}, state}

      true ->
        case Clay.Gateway.Limits.check(capability, :model) do
          :ok ->
            {task, state} = own(state, capability, reservation, upstream, nil)
            {:reply, {:ok, task.pid}, state}

          error ->
            {:reply, error, state}
        end
    end
  end

  # The caller withdraws the owners still waiting for the TPM budget, so this
  # server never waits on the limiter.
  def handle_call({:cancel, capability}, _from, state) do
    owners =
      for {_ref, %{capability: ^capability} = owner} <- state.tasks do
        Clay.Gateway.Stream.cancel(owner.pid)
        Map.take(owner, [:pid, :budgeted?])
      end

    state =
      for {ref, %{capability: ^capability}} <- state.pending, reduce: state do
        state -> expire_pending(state, ref)
      end

    {dropped, queue} = split_queue(state.queue, &(&1.request.capability == capability))
    {follower, followers} = Map.pop(state.followers, capability)
    Enum.each(List.wrap(follower) ++ dropped, &Process.exit(&1.request.client, :kill))
    if follower, do: forget(follower)

    {:reply, {:ok, owners}, serve(%{state | queue: queue, followers: followers})}
  end

  def handle_call(:drain, from, state) do
    state = begin_drain(state)

    if map_size(state.tasks) == 0 do
      {:reply, verdict(state), state}
    else
      {:noreply, %{state | waiters: [from | state.waiters]}}
    end
  end

  defp submit(ref, body, cost, client, state) do
    with :ok <- admission(state),
         {:ok, %{client: ^client} = pending} <- Map.fetch(state.pending, ref),
         :ok <- pending_live(pending),
         {:ok, session} <- Clay.Gateway.RunnerAuth.verify(pending.token, pending.peer),
         true <-
           Map.take(session, @request_policy_fields) ==
             Map.take(pending.session, @request_policy_fields),
         {:ok, _shape} <- Clay.Gateway.Shapes.fetch(session["image_digest"]),
         # A BYO session adds a key read and an X25519 open here, serialized in
         # this call like RunnerAuth.verify. Move both into the task if it shows.
         {:ok, provider} <- Clay.Gateway.Provider.fetch(session),
         tokens = cost.input_tokens + body["max_output_tokens"],
         budgeted? = provider.billing == :clay,
         :ok <- if(budgeted?, do: Clay.Gateway.TPMBudget.check(tokens), else: :ok),
         :ok <- screening_budget(provider, session),
         {:ok, reservation} <- Clay.Gateway.Ledger.reserve(session, hold(provider, cost.credits)) do
      reservation = cut_bound(reservation, provider, cost.input_tokens, body["max_output_tokens"])
      holder = HeldBody.start(body)
      streams = self()

      upstream = fn owner, grant ->
        case Clay.Gateway.RunnerAuth.verify(pending.token, pending.peer) do
          {:ok, current} ->
            if Map.take(current, @request_policy_fields) ==
                 Map.take(session, @request_policy_fields) do
              if is_nil(grant) or Clay.Gateway.TPMBudget.valid?(grant) do
                Clay.Gateway.Upstream.run(holder, provider, client, owner, fn ->
                  send(streams, {:answered, owner})
                end)
              else
                refuse_queued(client, 503)
              end
            else
              refuse_queued(client)
            end

          _ ->
            refuse_queued(client)
        end
      end

      {upstream, tokens} =
        if budgeted?, do: {upstream, tokens}, else: {&upstream.(&1, nil), nil}

      {task, state} =
        own(
          release_pending(state, ref),
          session["session_id"],
          reservation,
          upstream,
          client,
          tokens,
          holder
        )

      {{:ok, task.pid},
       %{
         state
         | held: Map.put(state.held, task.ref, cost.bytes),
           bodies: Map.put(state.bodies, Process.monitor(holder), task.ref)
       }}
    else
      :error -> {{:error, :admission_expired}, release_pending(state, ref)}
      false -> {{:error, :unauthorized}, release_pending(state, ref)}
      {:ok, _} -> {{:error, :unauthorized}, state}
      error -> {error, release_pending(state, ref)}
    end
  end

  # Azure stops generating and billing once a stream's connection closes, by
  # OpenRouter's and TrueFoundry's accounts, so a cut there settles a bound on
  # what it made by then. They disagree on OpenAI, and some providers behind
  # OpenRouter bill the whole response, so a cut on those settles the hold
  # until OpenAI's billing of a cut stream is measured.
  defp cut_bound(reservation, %{kind: :azure, billing: :clay}, input, output),
    do: Map.put(reservation, :cut_bound, %{input_tokens: input, max_output_tokens: output})

  defp cut_bound(reservation, _provider, _input, _output), do: reservation

  # Screening runs on Clay's keys even when the tenant's own key pays for the model.
  defp screening_budget(%{billing: :byo}, session) do
    case Clay.Gateway.Limits.check(session["tenant_id"], :byo_screening) do
      :ok ->
        :ok

      {:error, :rate_limited} ->
        Clay.Observability.rejection(:byo_screening_limited)
        {:error, :byo_screening_limited}
    end
  end

  defp screening_budget(_provider, _session), do: :ok

  # BYO model use is billed by the provider to the user's own key. The nominal
  # hold keeps the ledger row that screening, idempotency and audit join on.
  defp hold(%{billing: :byo}, _credits), do: Decimal.new("0.000000001")
  defp hold(_provider, credits), do: credits

  defp lease(state, request) do
    with :ok <- if(map_size(state.pending) < state.max_pending, do: :ok, else: :full),
         :ok <- room(state, request.bytes),
         :ok <- ceiling(state, request.bytes, reserved(state)) do
      ref = Process.monitor(request.client)
      timer = Process.send_after(self(), {:release, ref}, state.lease_ttl)

      pending =
        Map.merge(request, %{
          timer: timer,
          expires_at: System.monotonic_time(:millisecond) + state.lease_ttl
        })

      {:ok, ref, %{state | pending: Map.put(state.pending, ref, pending)}}
    end
  end

  # A body over 1 MiB that does not fit waits for room for up to `wait` ms.
  defp admit_body(state, request, from, wait) do
    large? = request.bytes > @ordinary_body

    result =
      if large? and not :queue.is_empty(state.queue), do: :full, else: lease(state, request)

    case result do
      {:ok, ref, state} -> {:reply, {:ok, ref, request.session}, state}
      :full when large? -> wait(state, request, from, wait)
      :full -> {:reply, {:error, :overloaded}, state}
      error -> {:reply, error, state}
    end
  end

  # Waiting frees the bodies a waiter waits for, not memory it needs for itself,
  # so only its own peak refuses it at once. `serve/1` checks it beside the rest.
  defp wait(state, request, from, wait) do
    case ceiling(state, request.bytes, []) do
      :ok -> {:noreply, enqueue(state, request, from, wait)}
      error -> {:reply, error, state}
    end
  end

  # A waiter is monitored like a lease, so one whose client dies frees its place.
  defp enqueue(state, request, from, wait) do
    ref = Process.monitor(request.client)
    timer = Process.send_after(self(), {:wait_over, ref}, wait)
    waiter = %{request: request, ref: ref, from: from, timer: timer}
    %{state | queue: :queue.in(waiter, state.queue)}
  end

  # Admits waiting bodies in arrival order for as long as the first one fits.
  defp serve(state) do
    case :queue.out(state.queue) do
      {:empty, _} ->
        state

      {{:value, waiter}, queue} ->
        rest = %{state | queue: queue}

        case with(:ok <- admission(rest), do: lease(rest, waiter.request)) do
          :full ->
            state

          {:ok, ref, admitted} ->
            answer(waiter, {:ok, ref, waiter.request.session})
            serve(admitted)

          error ->
            answer(waiter, error)
            serve(rest)
        end
    end
  end

  defp answer(waiter, reply) do
    forget(waiter)
    GenServer.reply(waiter.from, reply)
  end

  defp forget(waiter) do
    Process.cancel_timer(waiter.timer)
    Process.demonitor(waiter.ref, [:flush])
  end

  # Codex sends its next request as soon as it reads a response's terminal
  # event, while the answered request still settles and is screened. The next
  # one waits for it, within the body wait, instead of getting 409. One at a time.
  defp follow(state, request, from) do
    ref = Process.monitor(request.client)
    timer = Process.send_after(self(), {:follow_over, ref}, state.body_wait)
    deadline = System.monotonic_time(:millisecond) + state.body_wait
    follower = %{request: request, ref: ref, from: from, timer: timer, deadline: deadline}
    %{state | followers: Map.put(state.followers, request.capability, follower)}
  end

  # Admits each follower whose session is free now, with what is left of its wait.
  defp follow_up(state) do
    Enum.reduce(state.followers, state, fn {capability, follower}, state ->
      rest = %{state | followers: Map.delete(state.followers, capability)}

      with :ok <- admission(rest),
           :free <- busy(rest, capability) do
        forget(follower)
        left = max(follower.deadline - System.monotonic_time(:millisecond), 0)

        case admit_body(rest, follower.request, follower.from, left) do
          {:reply, reply, state} ->
            GenServer.reply(follower.from, reply)
            state

          {:noreply, state} ->
            state
        end
      else
        {:error, _} = error ->
          answer(follower, error)
          rest

        _busy ->
          state
      end
    end)
  end

  defp split_queue(queue, fun) do
    {matched, rest} = queue |> :queue.to_list() |> Enum.split_with(fun)
    {matched, :queue.from_list(rest)}
  end

  defp room(state, bytes) do
    limit =
      if bytes > @ordinary_body,
        do: state.max_body_bytes - state.ordinary_reserve,
        else: state.max_body_bytes

    if bytes + Enum.sum(reserved(state)) > limit, do: :full, else: :ok
  end

  # A body being read is not in memory yet and a held one may not have peaked, so
  # every large one is charged its whole peak.
  defp ceiling(%{memory_ceiling: ceiling}, bytes, others)
       when not is_nil(ceiling) and bytes > @ordinary_body do
    large = [bytes | others] |> Enum.filter(&(&1 > @ordinary_body)) |> Enum.sum()

    if :erlang.memory(:total) + @body_peak * large > ceiling do
      Clay.Observability.rejection(:memory_ceiling)
      {:error, :overloaded}
    else
      :ok
    end
  end

  defp ceiling(_state, _bytes, _others), do: :ok

  defp reserved(state),
    do: Enum.map(Map.values(state.pending), & &1.bytes) ++ Map.values(state.held)

  defp busy?(state, capability), do: busy(state, capability) != :free

  # `:answered` when the session's only request in flight has answered its
  # client and is settling or being screened.
  defp busy(state, capability) do
    %{owners: owners} = Clay.Gateway.Drain.status()
    owned? = fn {_, owner} -> owner.capability == capability end
    tasks = for {_, %{capability: ^capability} = task} <- state.tasks, do: task
    answered = for %{answered?: true, pid: pid} <- tasks, do: pid

    unanswered? = fn {_, owner} ->
      owner.capability == capability and owner.pid not in answered
    end

    cond do
      Map.has_key?(state.followers, capability) or Enum.any?(state.pending, owned?) or
          :queue.any(&(&1.request.capability == capability), state.queue) ->
        :busy

      Enum.any?(owners, unanswered?) ->
        :busy

      tasks == [] ->
        :free

      length(answered) == length(tasks) ->
        :answered

      true ->
        :busy
    end
  end

  defp own(state, capability, reservation, upstream, client, tokens \\ nil, holder \\ nil) do
    task =
      Task.Supervisor.async_nolink(state.supervisor, fn ->
        receive do
          {:run, lease} ->
            result = run_owner(state, reservation, upstream, client, tokens, holder)
            :ok = Clay.Gateway.Drain.finished(lease, result)
            result

          {:refused, error} ->
            if client, do: send(client, {:gateway_done, error})
            error
        end
      end)

    if holder, do: HeldBody.watch(holder, task.pid)

    case Clay.Gateway.Drain.own(task.pid, capability, reservation) do
      {:ok, lease} -> send(task.pid, {:run, lease})
      error -> send(task.pid, {:refused, error})
    end

    owner = %{
      capability: capability,
      reservation: reservation,
      pid: task.pid,
      budgeted?: tokens != nil,
      answered?: false
    }

    {task, %{state | tasks: Map.put(state.tasks, task.ref, owner)}}
  end

  defp run_owner(state, reservation, upstream, client, tokens, holder) do
    screening =
      if holder do
        Task.Supervisor.async_nolink(state.supervisor, fn ->
          case HeldBody.take(holder) do
            {:ok, body} -> Clay.Gateway.Screening.run(reservation, body, client)
            {:error, _} -> {:error, :screening_unavailable}
          end
        end)
      end

    result =
      if tokens do
        run_budgeted(reservation, upstream, client, tokens, state)
      else
        Clay.Gateway.Stream.run(reservation, upstream, state.supervisor, state.timeout)
      end

    if client, do: send(client, {:gateway_done, result})

    screening_result =
      if screening, do: Task.await(screening, to_timeout(second: 15)), else: :ok

    if result == :ok, do: screening_result, else: result
  end

  defp run_budgeted(reservation, upstream, client, tokens, state) do
    case Clay.Gateway.TPMBudget.acquire(tokens) do
      {:ok, grant} ->
        try do
          Clay.Gateway.Stream.run(
            reservation,
            fn owner -> upstream.(owner, grant) end,
            state.supervisor,
            state.timeout
          )
        after
          Clay.Gateway.TPMBudget.complete(grant)
        end

      {:error, :cancelled} ->
        Clay.Gateway.Stream.run(reservation, :cancelled, state.supervisor, state.timeout)

      {:error, _} ->
        Clay.Gateway.Stream.run(
          reservation,
          fn -> refuse_queued(client, 503) end,
          state.supervisor,
          state.timeout
        )
    end
  end

  defp refuse_queued(client, status \\ 401) do
    send(client, {:gateway_headers, status})
    {:ok, %{credits: Decimal.new(0), provider_request_id: nil}}
  end

  defp begin_drain(state) do
    if not state.draining? do
      :telemetry.execute([:clay, :gateway, :drain, :start], %{streams: map_size(state.tasks)}, %{
        server: self()
      })
    end

    state = Enum.reduce(Map.keys(state.pending), state, &expire_pending(&2, &1))

    waiters = :queue.to_list(state.queue) ++ Map.values(state.followers)
    for waiter <- waiters, do: answer(waiter, {:error, :draining})
    %{state | draining?: true, queue: :queue.new(), followers: %{}}
  end

  defp admission(%{draining?: true}), do: {:error, :draining}

  defp admission(_) do
    case Clay.Gateway.Drain.status() do
      %{draining: false, owners: owners} ->
        if Enum.any?(owners, fn {_, owner} -> owner.outcome != :active end),
          do: {:error, :settlement_failed},
          else: :ok

      %{draining: true} ->
        {:error, :draining}

      _ ->
        {:error, :recovery_required}
    end
  end

  @impl GenServer
  def handle_info({ref, result}, state) when is_map_key(state.tasks, ref) do
    Process.demonitor(ref, [:flush])
    finish(ref, result, state)
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, state) when is_map_key(state.tasks, ref),
    do: finish(ref, {:error, {:owner_exit, reason}}, state)

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state)
      when is_map_key(state.pending, ref),
      do: {:noreply, state |> release_pending(ref) |> serve()}

  # The body's holder exits once upstream has sent it and screening is done.
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state)
      when is_map_key(state.bodies, ref) do
    {task, bodies} = Map.pop(state.bodies, ref)
    {:noreply, serve(%{state | bodies: bodies, held: Map.delete(state.held, task)})}
  end

  def handle_info({:release, ref}, state), do: {:noreply, state |> expire_pending(ref) |> serve()}

  def handle_info({:answered, pid}, state) do
    tasks =
      Map.new(state.tasks, fn
        {ref, %{pid: ^pid} = task} -> {ref, %{task | answered?: true}}
        entry -> entry
      end)

    {:noreply, %{state | tasks: tasks}}
  end

  def handle_info({:follow_over, ref}, state) do
    case Enum.find(state.followers, fn {_, follower} -> follower.ref == ref end) do
      {capability, follower} ->
        answer(follower, {:error, :request_in_flight})
        {:noreply, %{state | followers: Map.delete(state.followers, capability)}}

      nil ->
        {:noreply, state}
    end
  end

  def handle_info({:wait_over, ref}, state) do
    {over, queue} = split_queue(state.queue, &(&1.ref == ref))
    Enum.each(over, &answer(&1, {:error, :overloaded}))
    {:noreply, serve(%{state | queue: queue})}
  end

  # A waiting body's or follower's client died, say with its connection.
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    {gone, queue} = split_queue(state.queue, &(&1.ref == ref))

    {left, followers} =
      Map.split_with(state.followers, fn {_, follower} -> follower.ref == ref end)

    Enum.each(gone ++ Map.values(left), &Process.cancel_timer(&1.timer))
    {:noreply, serve(%{state | queue: queue, followers: followers})}
  end

  defp pending_live(pending) do
    if System.monotonic_time(:millisecond) < pending.expires_at,
      do: :ok,
      else: {:error, :admission_expired}
  end

  defp expire_pending(state, ref) do
    if pending = state.pending[ref], do: Process.exit(pending.client, :kill)
    release_pending(state, ref)
  end

  defp release_pending(state, ref) do
    case Map.pop(state.pending, ref) do
      {nil, _} ->
        state

      {pending, remaining} ->
        Process.demonitor(ref, [:flush])
        Process.cancel_timer(pending.timer)
        %{state | pending: remaining}
    end
  end

  defp finish(ref, result, state) do
    owner = Map.fetch!(state.tasks, ref)

    failures =
      if result == :ok do
        state.failures
      else
        Map.put(
          state.failures,
          owner.reservation.id,
          owner |> Map.delete(:pid) |> Map.put(:outcome, result)
        )
      end

    state =
      %{
        state
        | tasks: Map.delete(state.tasks, ref),
          held: Map.delete(state.held, ref),
          failures: failures,
          draining?: state.draining? or result != :ok
      }
      |> serve()
      |> follow_up()

    if state.draining? and map_size(state.tasks) == 0 do
      for from <- state.waiters, do: GenServer.reply(from, verdict(state))
      {:noreply, %{state | waiters: []}}
    else
      {:noreply, state}
    end
  end

  defp verdict(%{failures: failures}) when map_size(failures) > 0,
    do: {:error, :settlement_failed}

  defp verdict(_), do: :ok
end
