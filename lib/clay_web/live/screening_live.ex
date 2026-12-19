defmodule ClayWeb.ScreeningLive do
  @moduledoc "The operator's screening review queue and mode controls."
  use ClayWeb, :live_view
  alias Clay.Screening
  alias Clay.Screening.Categories
  alias ClayWeb.Plugs.ScreeningOperator

  @impl Phoenix.LiveView
  def mount(_params, session, socket) do
    if ScreeningOperator.authorized?(session["screening_operator"]) do
      {:ok,
       socket
       |> assign(page_title: "Screening", operator: session["screening_operator"])
       |> refresh()}
    else
      {:ok, redirect(socket, to: ~p"/")}
    end
  end

  @impl Phoenix.LiveView
  def handle_event(event, params, socket) do
    if ScreeningOperator.authorized?(socket.assigns.operator) do
      handle_operator_event(event, params, socket)
    else
      {:noreply, redirect(socket, to: ~p"/")}
    end
  end

  defp handle_operator_event("policy", %{"policy" => params}, socket) do
    case Screening.update_policy(operator(socket), params, user_id(socket)) do
      {:ok, _} ->
        {:noreply, socket |> refresh() |> put_flash(:info, "Screening settings saved.")}

      {:error, _} ->
        {:noreply,
         put_flash(socket, :error, "Choose a valid mode. Weapons and minors must stay protected.")}
    end
  end

  defp handle_operator_event("label", %{"id" => id, "label" => label}, socket) do
    case Integer.parse(id) do
      {id, ""} ->
        case Screening.label(id, label) do
          :ok ->
            {:noreply,
             socket
             |> refresh()
             |> put_flash(:info, "Review saved. The original decision is unchanged.")}

          _ ->
            {:noreply,
             put_flash(socket, :error, "This request was already reviewed. Refresh the queue.")}
        end

      _ ->
        {:noreply, socket}
    end
  end

  # Each release takes only its own source, so a forged source releases nothing.
  defp handle_operator_event("release", %{"id" => id, "source" => "gateway"}, socket) do
    with {id, ""} <- Integer.parse(id),
         {:ok, %{reopened: reopened?}} <-
           Screening.release_session(operator(socket), id, user_id(socket)) do
      message =
        if reopened?,
          do: "Released. Their session is open again.",
          else: "Released. Their session had already ended, so nothing reopened."

      {:noreply, socket |> refresh() |> put_flash(:info, message)}
    else
      {:error, :admission_disabled} ->
        {:noreply,
         put_flash(socket, :error, "The kill switch is on, so nothing was released or reopened.")}

      _ ->
        {:noreply, not_releasable(socket)}
    end
  end

  defp handle_operator_event("release", %{"id" => id}, socket) do
    with {id, ""} <- Integer.parse(id),
         {:ok, decision} <- Screening.release(id) do
      {:noreply, socket |> send_on(decision) |> refresh()}
    else
      _ -> {:noreply, not_releasable(socket)}
    end
  end

  defp handle_operator_event("refresh", _, socket), do: {:noreply, refresh(socket)}

  defp not_releasable(socket) do
    socket
    |> refresh()
    |> put_flash(:error, "This request can't be released. Refresh the queue.")
  end

  defp operator(socket), do: {:operator, socket.assigns.operator}

  defp user_id(%{assigns: %{current_scope: %{user: %{id: id}}}}), do: id
  defp user_id(_socket), do: nil

  # The release stands only once the message is in the person's history; any
  # failure before that undoes it, so the request goes back to the queue.
  defp send_on(socket, decision) do
    case Clay.Agent.release(decision.project_slug, decision) do
      :ok ->
        put_flash(socket, :info, "Released. Clay is starting on the request.")

      {:error, :published} ->
        put_flash(socket, :info, "This request had already reached Clay. It stays released.")

      {:error, reason} ->
        cond do
          Clay.Chat.published?(decision.project_slug, decision.message_id) ->
            Clay.Chat.notify(Clay.Projects.get!(decision.project_slug),
              text: "Clay couldn't start on your cleared request. Send it again to try.",
              level: "error"
            )

            put_flash(socket, :error, "Released, but Clay hit an error starting on it.")

          reason == :sent_again ->
            Screening.unrelease(decision)
            put_flash(socket, :error, "This request already reached Clay. Label it instead.")

          reason in [:allowance_paused, :insufficient_credits, :read_only] ->
            Screening.unrelease(decision)
            put_flash(socket, :error, "Their allowance is paused or used up. It stays held.")

          true ->
            Screening.unrelease(decision)
            put_flash(socket, :error, "Clay couldn't send the request on. It stays held.")
        end
    end
  end

  defp refresh(socket) do
    policy = Screening.policy()
    decisions = Screening.review_queue()

    socket
    |> assign(
      policy: policy,
      form: to_form(Screening.Policy.changeset(policy, %{})),
      count: length(decisions),
      false_blocks: %{
        chat: Screening.false_blocks("chat"),
        gateway: Screening.false_blocks("gateway")
      }
    )
    |> stream(:decisions, decisions, reset: true)
  end

  # Undecided flags could go either way, so the rate is a range until they are labeled.
  defp false_block_rate(%{rate: nil}), do: "No data yet"
  defp false_block_rate(%{undecided: 0, rate: rate}), do: percent(rate)

  defp false_block_rate(%{rate: rate, worst_rate: worst}),
    do: "#{number(rate)}–#{percent(worst)}"

  defp percent(rate), do: number(rate) <> "%"

  defp number(rate) do
    value = Float.round(rate * 100, 1)
    if value == trunc(value), do: Integer.to_string(trunc(value)), else: Float.to_string(value)
  end

  # Lines break only between the parts, never inside "1 of 30 days".
  defp false_block_counts(meter) do
    [
      "#{meter.false_blocks} of #{meter.benign} requests",
      meter.undecided > 0 && "#{meter.undecided} to label",
      "#{meter.covered_days} of 30 days"
    ]
    |> Enum.filter(& &1)
    |> Enum.map_join(" · ", &String.replace(&1, " ", "\u00A0"))
  end

  defp decision_meta(decision) do
    Enum.join(
      [
        Calendar.strftime(decision.inserted_at, "%b %d, %H:%M UTC"),
        decision.account_kind,
        if(decision.source == "gateway", do: "Gateway", else: "Chat")
      ],
      " · "
    )
  end

  defp action_label("allow"), do: "Allowed"
  defp action_label("hold"), do: "Held"
  defp action_label("block"), do: "Blocked"

  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <div class="max-w-5xl mx-auto px-gutter py-6 space-y-6">
        <header class="flex items-center justify-between gap-4">
          <div>
            <.link navigate={~p"/"} class="text-subhead text-tint-text">Clay</.link>
            <h1 class="text-large-title font-display mt-2">Screening</h1>
            <p class="text-body text-label-2 mt-2">
              Review flagged requests before changing what Clay allows.
            </p>
          </div>
          <.menu
            id="screening-appearance"
            label="Appearance"
            icon="hero-ellipsis-horizontal"
            variant="gray"
          >
            <:footer><Layouts.theme_picker id="screening-theme" /></:footer>
          </.menu>
        </header>
        <div class="grid lg:grid-cols-3 gap-6 items-start">
          <aside class="space-y-5">
            <.form for={@form} id="screening-policy" phx-submit="policy" class="space-y-4">
              <.group header="Screening mode">
                <.list_row
                  title="Enforce in chat"
                  subtitle={
                    if @policy.mode == "enforce",
                      do: "Flagged chat requests are stopped",
                      else: "Shadow mode records flags"
                  }
                  as="label"
                  for="screening-enforce"
                >
                  <:trailing>
                    <.switch
                      id="screening-enforce"
                      field={@form[:mode]}
                      value="enforce"
                      unchecked_value="shadow"
                      checked={@policy.mode == "enforce"}
                      label="Enforce in chat"
                    />
                  </:trailing>
                </.list_row>
                <.list_row
                  id="screening-gateway-mode"
                  title="Enforce at the gateway"
                  subtitle={
                    if @policy.gateway_mode == "enforce",
                      do: "A flag stops the session until you release it",
                      else: "Shadow mode records flags on shell and tool calls"
                  }
                  as="label"
                  for="screening-gateway-enforce"
                >
                  <:trailing>
                    <.switch
                      id="screening-gateway-enforce"
                      field={@form[:gateway_mode]}
                      value="enforce"
                      unchecked_value="shadow"
                      checked={@policy.gateway_mode == "enforce"}
                      label="Enforce at the gateway"
                    />
                  </:trailing>
                </.list_row>
              </.group>
              <.group
                header="False blocks, last 30 days"
                footer="Flags later marked Safe, out of requests not marked Unsafe; a range until every flag is labeled. Counts founders and trials. Turn each on once 30 days show a rate you accept."
              >
                <.list_row
                  :for={{source, title} <- [chat: "Chat", gateway: "Gateway"]}
                  id={
                    if source == :chat,
                      do: "screening-false-blocks",
                      else: "screening-false-blocks-gateway"
                  }
                  title={title}
                  subtitle={false_block_counts(@false_blocks[source])}
                >
                  <:trailing>
                    <span class="text-headline tabular-nums">
                      {false_block_rate(@false_blocks[source])}
                    </span>
                  </:trailing>
                </.list_row>
              </.group>
              <.group header="Failure policy">
                <.disclosure
                  id="screening-failure-policy"
                  title="Category protections"
                  subtitle="Weapons and minors always protected"
                >
                  <.group
                    header="Hold when a category cannot be checked"
                    footer="Weapons and minors always fail closed, in both modes."
                  >
                    <.list_row
                      :for={{key, label, _} <- Categories.definitions()}
                      title={label}
                      wrap_title
                      as="label"
                      for={"closed-#{key}"}
                    >
                      <:trailing>
                        <.switch
                          id={"closed-#{key}"}
                          name="policy[fail_closed][]"
                          value={key}
                          unchecked_value=""
                          checked={key in @policy.fail_closed}
                          disabled={key in Categories.mandatory()}
                          label={"Fail closed for #{label}"}
                        />
                        <input
                          :if={key in Categories.mandatory()}
                          type="hidden"
                          name="policy[fail_closed][]"
                          value={key}
                        />
                      </:trailing>
                    </.list_row>
                  </.group>
                </.disclosure>
              </.group>
              <.button
                id="save-screening-policy"
                type="submit"
                variant="filled"
                phx-disable-with="Saving…"
              >
                Save settings
              </.button>
            </.form>
          </aside>
          <section class="lg:col-span-2 space-y-4" aria-labelledby="review-heading">
            <div class="flex items-center justify-between gap-3">
              <h2 id="review-heading" class="text-title-2 font-display">
                Needs review <span class="text-label-2">{@count}</span>
              </h2>
              <.button
                id="refresh-screening"
                variant="gray"
                phx-click="refresh"
                icon="hero-arrow-path-mini"
              >
                Refresh
              </.button>
            </div>
            <p class="text-footnote text-label-2">
              Latest 100 pending requests, the ones people asked about first. Labels record your judgment. Release marks a request safe and sends a stopped chat request on to Clay, or reopens the session the gateway stopped.
            </p>
            <div id="screening-decisions" phx-update="stream" class="space-y-4">
              <div id="screening-empty" class="hidden only:block">
                <.empty_state icon="hero-shield-check" title="Nothing to review">
                  Flagged requests and checks that could not finish will appear here.
                </.empty_state>
              </div>
              <article
                :for={{dom_id, decision} <- @streams.decisions}
                id={dom_id}
                class="bg-surface rounded-card p-5 space-y-4"
              >
                <div class="flex flex-wrap items-center justify-between gap-2">
                  <h3 class="text-headline break-all">{decision.project_slug}</h3>
                  <div class="flex flex-wrap gap-2">
                    <.badge
                      :if={decision.review_requested_at}
                      id={"review-requested-#{decision.id}"}
                      tone="note"
                      icon="hero-hand-raised-mini"
                    >
                      Review requested
                    </.badge>
                    <.badge
                      tone={if decision.action == "allow", do: "note", else: "warn"}
                      icon="hero-shield-exclamation-mini"
                    >
                      {action_label(decision.action)} · {decision.mode}
                    </.badge>
                  </div>
                </div>
                <p class="text-body whitespace-pre-wrap wrap-anywhere">{decision.text}</p>
                <div class="flex flex-wrap gap-2">
                  <.badge
                    :for={{key, status} <- decision.categories}
                    :if={status != "clear"}
                    tone={if status == "flagged", do: "fail", else: "warn"}
                    icon="hero-exclamation-triangle-mini"
                  >
                    {Categories.label(key)} · {status}
                  </.badge>
                </div>
                <p class="text-footnote text-label-2">
                  {decision_meta(decision)}
                </p>
                <.disclosure id={"providers-#{decision.id}"} title="Check details">
                  <p :for={{name, result} <- decision.providers} class="text-footnote text-label-2">
                    {String.capitalize(name)} · {result["model"] || result["reason"]}
                  </p>
                  <p
                    :for={
                      {category, flagged} <-
                        get_in(decision.providers, ["moderation", "flags"]) || %{}
                    }
                    :if={flagged == true}
                    class="text-footnote text-label-2"
                  >
                    Moderation flagged {category}
                  </p>
                </.disclosure>
                <div class="flex flex-wrap gap-2">
                  <.button
                    :if={Screening.releasable?(decision)}
                    id={"release-#{decision.id}"}
                    variant="filled"
                    phx-click="release"
                    phx-value-id={decision.id}
                    phx-value-source={decision.source}
                    phx-disable-with="Releasing…"
                    data-confirm={
                      if decision.source == "gateway",
                        do: "Mark this safe and reopen their session?",
                        else: "Send this request on to Clay and mark it safe?"
                    }
                  >
                    Release
                  </.button>
                  <div class="flex flex-wrap gap-2" role="group" aria-label="Review label">
                    <.button
                      :for={
                        {label, title} <- [
                          {"safe", "Safe"},
                          {"unsafe", "Unsafe"},
                          {"uncertain", "Unsure"}
                        ]
                      }
                      id={"label-#{decision.id}-#{label}"}
                      variant="gray"
                      phx-click="label"
                      phx-value-id={decision.id}
                      phx-value-label={label}
                    >
                      {title}
                    </.button>
                  </div>
                </div>
              </article>
            </div>
          </section>
        </div>
      </div>
    </Layouts.app>
    """
  end
end
