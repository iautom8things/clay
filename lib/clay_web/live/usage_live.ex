defmodule ClayWeb.UsageLive do
  use ClayWeb, :live_view
  alias Clay.{Allowance, Authz, Billing, Byo, Projects}
  alias Clay.Agent.{Antigravity, Codex}
  alias Clay.Agent.Catalog, as: AgentCatalog
  alias Clay.Billing.{Catalog, Trials}

  @impl Phoenix.LiveView
  def mount(params, _session, socket) do
    socket =
      assign(socket,
        payment_return: params["payment"] == "pending",
        checkout_id: params["checkout_id"],
        codex_subscribed?: false,
        local_loading: false
      )

    {:ok, load(socket)}
  end

  @impl Phoenix.LiveView
  def handle_event("refresh", _, socket) do
    if !socket.assigns.allowance.managed? and !socket.assigns.chatgpt.available? do
      Codex.AppServer.refresh()
      scope = socket.assigns.current_scope

      {:noreply,
       socket
       |> assign(local_loading: true)
       |> start_async(:local_dashboard, fn -> local_dashboard(scope) end)}
    else
      {:noreply, load(socket)}
    end
  end

  def handle_event("choose_offer", %{"offer" => key}, socket) do
    case Catalog.fetch(key) do
      {:ok, offer} when not is_map_key(offer, "seat_limit") ->
        {:noreply, assign(socket, selected_offer: {key, offer})}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("cancel_offer", _, socket), do: {:noreply, assign(socket, selected_offer: nil)}
  def handle_event("open_trial", _, socket), do: {:noreply, assign(socket, trial_sheet: true)}
  def handle_event("close_trial", _, socket), do: {:noreply, assign(socket, trial_sheet: false)}

  def handle_event("chatgpt_sign_out", _, socket) do
    socket =
      case Clay.ChatGPT.sign_out() do
        {:ok, :not_revoked} ->
          put_flash(
            socket,
            :error,
            "Signed out here, but ChatGPT didn't confirm it revoked Clay's session. " <>
              "To end it now, log out of all devices in ChatGPT's security settings."
          )

        {:ok, _revoked_or_nothing_to_revoke} ->
          put_flash(socket, :info, "Signed out of ChatGPT")

        {:error, :unavailable} ->
          put_flash(socket, :error, "Clay couldn't sign out just now. Try again.")

        {:error, :not_offered} ->
          socket
      end

    {:noreply, assign(socket, chatgpt: Clay.ChatGPT.status())}
  end

  def handle_event("byo_disconnect", _, socket) do
    scope = socket.assigns.current_scope

    socket =
      case Byo.disconnect(scope) do
        {:ok, _} -> put_flash(socket, :info, "OpenRouter disconnected")
        _ -> put_flash(socket, :error, "Couldn't disconnect OpenRouter. Please try again.")
      end

    {:noreply, assign(socket, byo: Byo.status(scope))}
  end

  @impl Phoenix.LiveView
  def handle_async(:local_dashboard, {:ok, summary}, socket) do
    {:noreply, assign(socket, local_summary: summary, local_loading: false)}
  end

  def handle_async(:local_dashboard, {:exit, _reason}, socket) do
    {:noreply, assign(socket, local_loading: false)}
  end

  @impl Phoenix.LiveView
  def handle_info({:codex_probe, _home}, socket) do
    case socket.assigns.local_summary do
      %{} = summary when not socket.assigns.allowance.managed? ->
        now = DateTime.utc_now()
        harnesses = refresh_codex_harness(summary.harnesses)
        windows = merge_live_codex_window(summary.windows, now)

        {:noreply,
         assign(socket, local_summary: %{summary | harnesses: harnesses, windows: windows})}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_info(_msg, socket), do: {:noreply, socket}

  defp load(socket) do
    scope = socket.assigns.current_scope

    :ok =
      Authz.authorize(
        scope,
        :read,
        {:tenant, scope.tenant_id}
      )

    allowance = Allowance.snapshot(scope)
    chatgpt = Clay.ChatGPT.status()
    local_unmetered? = !allowance.managed? and !chatgpt.available?

    socket =
      if local_unmetered? and connected?(socket) and !socket.assigns.codex_subscribed? do
        Phoenix.PubSub.subscribe(Clay.PubSub, "codex:account")
        assign(socket, codex_subscribed?: true)
      else
        socket
      end

    local_summary = if local_unmetered?, do: cached_local_dashboard()

    socket =
      socket
      |> assign(
        page_title:
          cond do
            Clay.Local.enabled?() -> "Model use"
            !allowance.managed? -> "Usage & plans"
            true -> "Your allowance"
          end,
        allowance: allowance,
        local_summary: local_summary,
        local_loading: local_unmetered? and connected?(socket),
        payment_state:
          if(allowance.managed? and socket.assigns.payment_return,
            do: Billing.payment_state(scope, socket.assigns.checkout_id)
          ),
        selected_offer: nil,
        portal?: if(allowance.managed?, do: Billing.portal?(scope), else: false),
        trial: if(allowance.managed?, do: Trials.status(scope)),
        byo: if(allowance.managed?, do: Byo.status(scope)),
        chatgpt: chatgpt,
        trial_sheet: false,
        now: DateTime.utc_now(),
        checkout_form: to_form(%{}),
        offers:
          if(allowance.managed?,
            do:
              Catalog.all()
              |> Enum.filter(fn {_key, offer} -> is_nil(offer["seat_limit"]) end)
              |> Enum.sort_by(fn {_key, offer} -> offer["amount"] end),
            else: []
          )
      )

    if local_unmetered? and connected?(socket) do
      start_async(socket, :local_dashboard, fn -> local_dashboard(scope) end)
    else
      socket
    end
  end

  # Clay Local has no credits: the owner's ChatGPT plan pays for every turn.
  @impl Phoenix.LiveView
  def render(%{chatgpt: %{available?: true}} = assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <div id="usage-page" class="mx-auto max-w-2xl px-gutter py-8 flex flex-col gap-6">
        <.button
          id="usage-back"
          navigate={~p"/"}
          variant="plain"
          icon="hero-chevron-left"
          class="self-start"
        >
          Projects
        </.button>
        <header class="flex flex-col gap-2">
          <h1 class="text-large-title font-display">Model use</h1>
          <p class="text-body text-label-2">
            Clay Local runs every design turn on your own ChatGPT plan.
          </p>
        </header>
        <.group>
          <.list_row id="chatgpt-plan" title="ChatGPT plan" subtitle={plan_line(@chatgpt)}>
            <:leading>
              <.status
                tone={if(@chatgpt.signed_in?, do: "pass", else: "neutral")}
                glyph={if(@chatgpt.signed_in?, do: "check", else: "info")}
              />
            </:leading>
            <:trailing>
              <.button
                :if={@chatgpt.signed_in?}
                id="chatgpt-sign-out"
                variant="plain"
                size="sm"
                popovertarget="chatgpt-sign-out-sheet"
              >
                Sign out
              </.button>
              <.form
                :if={!@chatgpt.signed_in?}
                for={%{}}
                id="chatgpt-sign-in"
                action={~p"/chatgpt/sign-in"}
                method="post"
              >
                <.button id="chatgpt-sign-in-submit" type="submit" variant="tinted" size="sm">
                  Sign in with ChatGPT
                </.button>
              </.form>
            </:trailing>
          </.list_row>
        </.group>
        <.form
          :if={!@chatgpt.signed_in? and @chatgpt.account}
          for={%{}}
          id="chatgpt-new-account"
          action={~p"/chatgpt/sign-in?account=new"}
          method="post"
          class="self-start"
        >
          <.button id="chatgpt-new-account-submit" type="submit" variant="plain" size="sm">
            Use a different account
          </.button>
        </.form>
        <.action_sheet
          :if={@chatgpt.signed_in?}
          id="chatgpt-sign-out-sheet"
          title="Sign out of ChatGPT?"
          message="Clay revokes its session and forgets your tokens. Turns stop until you sign in again."
          confirm_label="Sign out"
          on_confirm="chatgpt_sign_out"
        />
        <p class="text-footnote text-label-2">
          Plus and Pro plans can share usage. When your plan's limit is reached, Clay stops
          and says so. It never switches to another way of paying.
        </p>
      </div>
    </Layouts.app>
    """
  end

  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <div id="usage-page" class="mx-auto max-w-2xl px-gutter py-8 flex flex-col gap-6">
        <.button
          id="usage-back"
          navigate={~p"/"}
          variant="plain"
          icon="hero-chevron-left"
          class="self-start"
        >
          Projects
        </.button>
        <header class="flex items-start justify-between gap-3">
          <div class="flex flex-col gap-1.5">
            <h1 class="text-large-title font-display">
              {if @allowance.managed?, do: "Your allowance", else: "Usage & plans"}
            </h1>
            <p :if={@allowance.managed?} class="text-body text-label-2">
              Room to make, revise and get the fit right.
            </p>
            <p :if={!@allowance.managed?} id="usage-local" class="text-body text-label-2">
              No allowance needed. Clay on this computer runs on your own model accounts.
            </p>
          </div>
          <.button
            :if={!@allowance.managed?}
            id="usage-refresh"
            phx-click="refresh"
            variant="gray"
            size="sm"
            icon="hero-arrow-path-mini"
            loading={@local_loading}
            class="shrink-0 mt-1"
          >
            Refresh
          </.button>
        </header>

        <div
          :if={!@allowance.managed? && @local_summary}
          id="usage-local-dashboard"
          class="flex flex-col gap-6"
        >
          <.card variant="on_canvas">
            <.stat_group id="usage-stats">
              <.stat
                value={
                  if is_integer(@local_summary.turns), do: format_int(@local_summary.turns), else: "—"
                }
                label="recent turns"
              />
              <.stat
                value={
                  if is_integer(@local_summary.tokens),
                    do: format_tokens(@local_summary.tokens),
                    else: "—"
                }
                label="tokens"
              />
              <.stat
                value={
                  if is_number(@local_summary.cost_usd),
                    do: format_usd(@local_summary.cost_usd),
                    else: "—"
                }
                label="API-equivalent"
              />
            </.stat_group>
          </.card>

          <.group header="Harnesses">
            <.list_row
              :for={h <- @local_summary.harnesses}
              id={"usage-harness-#{h.id}"}
              title={h.name}
              subtitle={h.detail}
              navigate={h.path}
              chevron={not is_nil(h.path)}
            >
              <:leading>
                <.status tone={h.tone} glyph={if(h.tone == "pass", do: "check", else: "info")} />
              </:leading>
              <:trailing>
                <.badge tone={h.tone}>{h.status}</.badge>
              </:trailing>
            </.list_row>
          </.group>

          <.group :if={@local_summary.windows != []} header="Plan windows">
            <div
              :for={w <- @local_summary.windows}
              id={"usage-window-#{w.id}"}
              class="px-4 py-3.5 flex flex-col gap-2 border-b border-separator last:border-b-0"
            >
              <div class="flex items-baseline justify-between gap-3">
                <span class="text-subhead font-semibold">{w.label}</span>
                <span class="text-footnote text-label-2 tabular-nums">
                  {round(w.used_percent)}% used{if w.resets, do: " · resets #{w.resets}", else: ""}
                </span>
              </div>
              <.bar value={min(w.used_percent / 100.0, 1.0)} label={w.label} />
            </div>
          </.group>

          <.group :if={@local_summary.models != []} header="Recent usage by model">
            <.list_row
              :for={m <- @local_summary.models}
              id={"usage-model-#{m.key}"}
              title={m.label}
              subtitle={"#{m.turns} #{if m.turns == 1, do: "turn", else: "turns"} · #{format_tokens(m.tokens)} tokens"}
            >
              <:trailing>
                <span class="text-footnote text-label-2 tabular-nums">
                  {if m.cost_usd > 0, do: format_usd(m.cost_usd), else: "—"}
                </span>
              </:trailing>
            </.list_row>
          </.group>

          <div class="flex flex-wrap items-center gap-3">
            <.button
              id="usage-open-comparisons"
              navigate={~p"/comparisons"}
              variant="tinted"
              icon="hero-scale"
            >
              View comparisons
            </.button>
            <.button id="usage-open-fit" navigate={~p"/fit"} variant="gray" icon="k-measure">
              Printer fit
            </.button>
          </div>
        </div>
        <%= if @allowance.managed? do %>
          <ClayWeb.TrialComponents.trial status={@trial} now={@now} sheet={@trial_sheet} />
          <.notice :if={@payment_state == :pending} id="payment-pending" icon="hero-clock-mini">
            We're waiting for payment confirmation. Your balance updates after payment is verified.
            <.button id="payment-refresh" variant="plain" size="sm" phx-click="refresh">
              Check again
            </.button>
          </.notice>
          <.notice
            :if={@payment_state == :confirmed}
            id="payment-confirmed"
            icon="hero-check-circle-mini"
          >
            Payment confirmed.
          </.notice>
          <.card variant="on_canvas">
            <div class="flex flex-col gap-4">
              <div class="flex items-center justify-between gap-3">
                <div>
                  <p class="text-footnote text-label-2">Ready for your next design</p>
                  <p id="usage-balance" class="text-title-1 font-display">
                    {Catalog.quantity(@allowance.balance)}
                  </p>
                </div>
                <.ring value={@allowance.fraction} size="lg" label="Design allowance remaining" />
              </div>
              <.bar value={@allowance.fraction} label="Design allowance remaining" />
              <.notice :if={@allowance.out? and !@allowance.read_only?} id="usage-out" tone="warn">
                You're out of {Catalog.units()["plural"]}. Pick a pack below to keep making. Your saved projects stay available.
              </.notice>
              <.notice
                :if={@allowance.low? and !@allowance.out? and !@allowance.read_only?}
                id="usage-low"
                tone="warn"
              >
                Running low. Pick a pack below when you're ready. We never buy one automatically.
              </.notice>
              <ClayWeb.AllowanceComponents.read_only
                :if={@allowance.read_only?}
                state={@allowance}
                show_link={false}
              />
              <.group>
                <.list_row
                  id="usage-fit"
                  title={Catalog.quantity(@allowance.fit, :fit)}
                  subtitle="Separate allowance for a revision after a part doesn't fit."
                />
                <.list_row
                  id="usage-dollars"
                  title={Catalog.money(@allowance.spent)}
                  subtitle="Metered model and sandbox cost used so far. This is not an additional charge."
                />
              </.group>
              <p class="text-footnote text-label-2">
                Monthly allowance is used before packs and doesn't roll over. Packs keep their own expiry date.
              </p>
            </div>
          </.card>
          <section id="usage-offers" aria-labelledby="offers-title" class="flex flex-col gap-3">
            <h2 id="offers-title" class="text-title-2 font-display">Keep making</h2>
            <p class="text-footnote text-label-2">
              Choose once. Payment confirmation adds your allowance.
            </p>
            <.group>
              <div :for={{key, offer} <- @offers} id={"offer-#{key}"}>
                <.list_row title={offer["name"]} subtitle={offer_details(offer)}>
                  <:trailing>
                    <.button
                      id={"buy-#{key}"}
                      phx-click={show_sheet("checkout-sheet") |> JS.push("choose_offer")}
                      phx-value-offer={key}
                      variant="tinted"
                      size="sm"
                    >
                      {Catalog.offer_money(offer)}
                    </.button>
                  </:trailing>
                </.list_row>
              </div>
            </.group>
            <.sheet
              id="checkout-sheet"
              show={@selected_offer != nil}
              title="Review your allowance"
              detents={[:fit]}
              on_close={JS.push("cancel_offer")}
            >
              <.form
                :if={@selected_offer}
                for={@checkout_form}
                id="pack-checkout"
                action={~p"/billing/checkout"}
                method="post"
                class="flex flex-col gap-3"
              >
                <h3 id="checkout-selection" class="text-headline">
                  {elem(@selected_offer, 1)["name"]} · {Catalog.offer_money(elem(@selected_offer, 1))}
                </h3>
                <p class="text-footnote text-label-2">{offer_details(elem(@selected_offer, 1))}</p>
                <input type="hidden" name="offer" value={elem(@selected_offer, 0)} />
                <ClayWeb.HumanCheck.field id="checkout-human-check" action="checkout" />
                <.notice :if={!Clay.Turnstile.available?()} id="checkout-unavailable" tone="warn">
                  Checkout isn't available here yet. Your saved projects stay available.
                </.notice>
                <div class="flex gap-2">
                  <.button
                    id="checkout-submit"
                    type="submit"
                    variant="filled"
                    disabled={!Clay.Turnstile.available?()}
                  >
                    Continue to payment
                  </.button>
                  <.button
                    id="checkout-cancel"
                    type="button"
                    variant="plain"
                    phx-click={hide_sheet("checkout-sheet")}
                  >
                    Cancel
                  </.button>
                </div>
              </.form>
            </.sheet>
          </section>
          <section id="own-key" aria-labelledby="own-key-title" class="flex flex-col gap-3">
            <h2 id="own-key-title" class="text-title-2 font-display">Your own model key</h2>
            <p class="text-footnote text-label-2">
              Pay for AI model use on your OpenRouter account. Credits still cover sandbox time.
            </p>
            <.group>
              <.list_row
                id="byo-openrouter"
                title="OpenRouter"
                subtitle={byo_subtitle(@byo)}
              >
                <:leading>
                  <.status
                    tone={if(@byo.provider, do: "pass", else: "neutral")}
                    glyph={if(@byo.provider, do: "check", else: "info")}
                  />
                </:leading>
                <:trailing>
                  <.button
                    :if={@byo.provider}
                    id="byo-disconnect"
                    variant="plain"
                    size="sm"
                    popovertarget="byo-disconnect-sheet"
                  >
                    Disconnect
                  </.button>
                  <.form
                    :if={!@byo.provider and @byo.available?}
                    for={@checkout_form}
                    id="byo-connect"
                    action={~p"/byo/openrouter"}
                    method="post"
                  >
                    <.button id="byo-connect-submit" type="submit" variant="tinted" size="sm">
                      Connect
                    </.button>
                  </.form>
                </:trailing>
              </.list_row>
            </.group>
            <.action_sheet
              :if={@byo.provider}
              id="byo-disconnect-sheet"
              title="Disconnect OpenRouter?"
              message="Clay deletes its copy of your key and running sessions stop using it. Connecting again needs a new approval on OpenRouter."
              confirm_label="Disconnect"
              on_confirm="byo_disconnect"
            />
            <p :if={@byo.available? or @byo.provider} class="text-footnote text-label-2">
              While your key is connected, Clay never switches to its own. If OpenRouter
              refuses a request, add funds there or disconnect here.
            </p>
          </section>
          <.form
            :if={@portal?}
            for={@checkout_form}
            id="billing-portal"
            action={~p"/billing/portal"}
            method="post"
          >
            <.button id="manage-billing" type="submit" variant="plain">Manage billing</.button>
          </.form>
        <% end %>
      </div>
    </Layouts.app>
    """
  end

  defp byo_subtitle(%{provider: nil, available?: false}),
    do: "Not available here yet. Credits pay for model use."

  defp byo_subtitle(%{provider: nil}), do: "Not connected. Credits pay for model use."

  defp byo_subtitle(%{connected_at: connected_at}),
    do: "Connected #{Calendar.strftime(connected_at, "%b %-d, %Y")}. Pays for model use."

  defp offer_details(offer) do
    validity =
      if offer["mode"] == "subscription",
        do: "each month",
        else: "valid for #{offer["months"]} months"

    "#{Catalog.quantity(offer["credits"])} · #{Catalog.quantity(offer["fit_credits"], :fit)} · #{validity}"
  end

  defp plan_line(%{signed_in?: true, account: %{email: email}}) when is_binary(email),
    do: "Signed in as #{email}. Your plan pays for model use."

  defp plan_line(%{signed_in?: true}), do: "Signed in. Your plan pays for model use."

  defp plan_line(%{account: %{email: email}}) when is_binary(email),
    do: "Not signed in. Sign in again as #{email} to start designing."

  defp plan_line(_status), do: "Not signed in. Sign in to start designing."

  defp cached_local_dashboard do
    now = DateTime.utc_now()

    windows =
      case Codex.AppServer.plan() do
        %{} = plan -> build_window("codex", plan, now)
        _ -> []
      end

    %{
      turns: nil,
      tokens: nil,
      cost_usd: nil,
      harnesses: harness_rows(cached?: true),
      windows: windows,
      models: []
    }
  end

  defp local_dashboard(scope) do
    projects = Projects.list(scope)

    rows =
      Enum.flat_map(projects, fn project ->
        (project.agent_usage || [])
        |> Enum.filter(&is_map/1)
      end)

    {turns, tokens, cost_usd, by_model, latest_plans} =
      Enum.reduce(rows, {0, 0, 0.0, %{}, %{}}, fn row, {turns, tokens, cost, models, plans} ->
        t = row_tokens(row)

        c =
          if is_number(row["estimated_cost_usd"]) and row["estimated_cost_usd"] >= 0,
            do: row["estimated_cost_usd"] * 1.0,
            else: 0.0

        backend = row["backend"] || "unknown"
        model = row["model"]
        key = "#{backend}:#{model || "default"}"

        models =
          Map.update(
            models,
            key,
            %{
              key: String.replace(key, ~r/[^a-zA-Z0-9_-]/, "-"),
              label: AgentCatalog.label(backend, model, nil),
              turns: 1,
              tokens: t,
              cost_usd: c
            },
            fn m -> %{m | turns: m.turns + 1, tokens: m.tokens + t, cost_usd: m.cost_usd + c} end
          )

        plans = put_latest_plan(plans, backend, row)
        {turns + 1, tokens + t, cost + c, models, plans}
      end)

    live_codex_plan =
      case Codex.AppServer.plan() do
        %{} = plan -> %{"codex" => %{at: DateTime.utc_now(), plan: plan}}
        _ -> %{}
      end

    now = DateTime.utc_now()

    windows =
      latest_plans
      |> Map.merge(live_codex_plan)
      |> Enum.flat_map(fn {backend, %{plan: plan}} ->
        build_window(backend, plan, now)
      end)
      |> Enum.sort_by(& &1.id)

    models =
      by_model
      |> Map.values()
      |> Enum.sort_by(&{-&1.turns, -&1.tokens})
      |> Enum.take(10)

    %{
      turns: turns,
      tokens: tokens,
      cost_usd: cost_usd,
      harnesses: harness_rows(cached?: false),
      windows: windows,
      models: models
    }
  end

  defp refresh_codex_harness(harnesses) do
    codex_row = codex_harness_row()

    Enum.map(harnesses, fn
      %{id: "codex"} -> codex_row
      other -> other
    end)
  end

  defp merge_live_codex_window(windows, now) do
    case Codex.AppServer.plan() do
      %{} = plan ->
        codex_windows = build_window("codex", plan, now)

        windows
        |> Enum.reject(&String.starts_with?(&1.id, "codex-"))
        |> Kernel.++(codex_windows)
        |> Enum.sort_by(& &1.id)

      _ ->
        windows
    end
  end

  defp row_tokens(row) do
    ~w(ordinary_input cache_write cache_read output)
    |> Enum.reduce(0, fn key, acc ->
      val = row[key]
      if is_integer(val) and val > 0, do: acc + val, else: acc
    end)
  end

  defp put_latest_plan(plans, backend, %{"plan" => %{"used_percent" => used} = plan} = row)
       when is_number(used) do
    at =
      case is_binary(row["at"]) && DateTime.from_iso8601(row["at"]) do
        {:ok, dt, _} -> dt
        _ -> ~U[1970-01-01 00:00:00Z]
      end

    case Map.get(plans, backend) do
      %{at: prev} when prev != nil ->
        if DateTime.compare(at, prev) == :gt,
          do: Map.put(plans, backend, %{at: at, plan: plan}),
          else: plans

      _ ->
        Map.put(plans, backend, %{at: at, plan: plan})
    end
  end

  defp put_latest_plan(plans, _backend, _row), do: plans

  defp build_window(backend, plan, now) when is_map(plan) do
    label = plan_field(plan, :label)
    window = plan_field(plan, :window)
    used = plan_field(plan, :used_percent)

    if is_binary(label) and is_binary(window) and is_number(used) do
      resets_dt =
        case plan_field(plan, :resets_at) do
          %DateTime{} = dt ->
            dt

          iso when is_binary(iso) ->
            case DateTime.from_iso8601(iso) do
              {:ok, dt, _} -> dt
              _ -> nil
            end

          _ ->
            nil
        end

      # Skip expired windows whose reset time is already in the past.
      if resets_dt && DateTime.compare(resets_dt, now) == :lt do
        []
      else
        resets =
          if resets_dt do
            local =
              resets_dt
              |> DateTime.to_unix()
              |> :calendar.system_time_to_local_time(:second)
              |> NaiveDateTime.from_erl!()

            if DateTime.diff(resets_dt, now) in 0..86_400,
              do: Calendar.strftime(local, "%H:%M"),
              else: Calendar.strftime(local, "%b %-d")
          end

        [
          %{
            id: "#{backend}-#{String.replace(window, ~r/[^a-zA-Z0-9_-]/, "-")}",
            label: "#{label} · #{window_label(window)}",
            used_percent: used,
            resets: resets
          }
        ]
      end
    else
      []
    end
  end

  defp build_window(_backend, _plan, _now), do: []

  defp plan_field(plan, key) when is_atom(key) do
    case Map.fetch(plan, key) do
      {:ok, value} -> value
      :error -> Map.get(plan, Atom.to_string(key))
    end
  end

  defp window_label(name) do
    if String.ends_with?(name, "window") do
      name
    else
      case name do
        "five_hour" -> "5-hour window"
        "five-hour" -> "5-hour window"
        "seven_day" -> "7-day window"
        other -> String.replace(other, "_", " ") <> " window"
      end
    end
  end

  defp codex_harness_row do
    codex_label = Codex.AppServer.account_label()

    codex_ready? =
      not String.starts_with?(codex_label, "Signed out") and
        not String.starts_with?(codex_label, "Codex sign-in unavailable")

    %{
      id: "codex",
      name: "Codex",
      status:
        cond do
          String.starts_with?(codex_label, "Checking") -> "Checking"
          codex_ready? -> "Ready"
          true -> "Check login"
        end,
      tone:
        cond do
          String.starts_with?(codex_label, "Checking") -> "neutral"
          codex_ready? -> "pass"
          true -> "warn"
        end,
      detail: codex_label,
      path: nil
    }
  end

  defp harness_rows(opts) do
    cached? = Keyword.get(opts, :cached?, false)
    claude_installed? = not is_nil(System.find_executable("claude"))

    antigravity =
      if Antigravity.Setup.available?() do
        status =
          if cached?, do: Antigravity.Setup.cached_status(), else: Antigravity.Setup.status()

        {status_text, tone, detail} =
          case status.state do
            :ready ->
              {"Ready", "pass",
               if(status.method == "gemini-api-key",
                 do: "Gemini API key",
                 else: "Google sign-in · #{length(status.models)} models"
               )}

            :signed_out ->
              {"Signed out", "warn", "Open Antigravity setup to sign in"}

            :broken ->
              {"Needs repair", "fail", "Check Antigravity setup"}

            _ ->
              {"Not installed", "neutral", "Install from Antigravity setup"}
          end

        [
          %{
            id: "antigravity",
            name: "Antigravity",
            status: status_text,
            tone: tone,
            detail: detail,
            path: ~p"/settings/antigravity"
          }
        ]
      else
        []
      end

    grok_installed? = not is_nil(System.find_executable("grok"))

    [
      %{
        id: "claude",
        name: "Claude Code",
        status: if(claude_installed?, do: "Installed", else: "Not found"),
        tone: if(claude_installed?, do: "pass", else: "neutral"),
        detail:
          if(claude_installed?, do: "Local Claude CLI", else: "Install claude CLI to enable"),
        path: nil
      },
      codex_harness_row()
    ] ++
      antigravity ++
      [
        %{
          id: "grok",
          name: "Grok",
          status: if(grok_installed?, do: "Installed", else: "Not configured"),
          tone: if(grok_installed?, do: "pass", else: "neutral"),
          detail: if(grok_installed?, do: "Local Grok CLI", else: "Not configured on this Mac"),
          path: nil
        }
      ]
  end

  defp format_int(n) when is_integer(n), do: Integer.to_string(n)
  defp format_int(_), do: "0"

  defp format_tokens(n) when is_integer(n) and n >= 1_000_000,
    do: "#{:erlang.float_to_binary(n / 1_000_000, decimals: 1)}M"

  defp format_tokens(n) when is_integer(n) and n >= 1_000,
    do: "#{:erlang.float_to_binary(n / 1_000, decimals: 1)}K"

  defp format_tokens(n) when is_integer(n), do: Integer.to_string(n)
  defp format_tokens(_), do: "0"

  defp format_usd(n) when is_number(n) and n >= 0,
    do: "$" <> :erlang.float_to_binary(n * 1.0, decimals: 2)

  defp format_usd(_), do: "$0.00"
end
