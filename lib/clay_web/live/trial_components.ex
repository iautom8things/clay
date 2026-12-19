defmodule ClayWeb.TrialComponents do
  @moduledoc "The card-on-file trial on the usage page, one state at a time."
  use ClayWeb, :html
  alias Clay.Billing.Catalog

  attr :status, :map, required: true
  attr :now, DateTime, required: true
  attr :sheet, :boolean, default: false

  def trial(assigns) do
    trial = assigns.status.trial
    terms = assigns.status.terms

    assigns =
      assign(assigns,
        state: state(assigns.status, assigns.now),
        trial: trial,
        days: terms["days"],
        cap: dollars(Catalog.cost(terms["credits"])),
        dollar: dollars(Decimal.div(terms["verification"]["amount"], 100))
      )

    ~H"""
    <section :if={@state != :hidden} id="usage-trial" aria-label="Free trial">
      <.card :if={@state == :offer} id="trial-offer" variant="on_canvas">
        <div class="flex flex-col gap-3">
          <div class="flex flex-col gap-1">
            <h2 class="text-title-2 font-display">Try Clay free for {@days} days</h2>
            <p class="text-body text-label-2">
              {@cap} of design time for one project. No charge, and nothing renews.
            </p>
          </div>
          <.notice :if={@status.full?} id="trial-full" title="This month's trials are full">
            Save your card to join the waitlist. Your trial starts when a spot opens, and we'll email you.
          </.notice>
          <p class="text-footnote text-label-2">
            A card on file keeps trials to one per person. We check it with Stripe and don't charge it.
          </p>
          <.button
            id="trial-start"
            variant="filled"
            class="self-start"
            phx-click={show_sheet("trial-sheet") |> JS.push("open_trial")}
          >
            {if @status.full?, do: "Join the waitlist", else: "Start free trial"}
          </.button>
        </div>
      </.card>

      <.notice
        :if={@state == :pending}
        id="trial-pending"
        tone="neutral"
        title="Finish your card check"
      >
        Your trial starts once Stripe confirms your card. If you closed the card page, open it again.
        <div class="mt-2 flex flex-wrap gap-2">
          <.button
            id="trial-resume"
            variant="tinted"
            size="sm"
            phx-click={show_sheet("trial-sheet") |> JS.push("open_trial")}
          >
            Open card check
          </.button>
          <.button id="trial-refresh" variant="plain" size="sm" phx-click="refresh">
            Check again
          </.button>
        </div>
      </.notice>

      <.notice
        :if={@state == :verification_required}
        id="trial-verify"
        tone="warn"
        title="One more step to start your trial"
      >
        We need a {@dollar} charge to confirm this card. Stripe refunds it right after the check.
        <div class="mt-2">
          <.button
            id="trial-confirm"
            variant="tinted"
            size="sm"
            phx-click={show_sheet("trial-sheet") |> JS.push("open_trial")}
          >
            Confirm with {@dollar}
          </.button>
        </div>
      </.notice>

      <.notice
        :if={@state == :waitlisted}
        id="trial-waitlisted"
        icon="hero-clock-mini"
        title={"You're number #{@status.position} on the waitlist"}
      >
        Your card is saved and hasn't been charged. Your trial starts on its own when a spot opens, and we'll email you.
      </.notice>

      <.card :if={@state == :active} id="trial-active" variant="on_canvas">
        <div class="flex flex-col gap-2">
          <div class="flex items-center justify-between gap-3">
            <h2 class="text-headline">Free trial</h2>
            <.badge tone="tint">{days_left(@trial.ends_at, @now)}</.badge>
          </div>
          <p class="text-body text-label-2">
            Ends {date(@trial.ends_at)}. One project, up to {@cap} of design time.
          </p>
          <p class="text-footnote text-label-2">
            Nothing is charged when it ends. Your projects become read-only until you pick a pack or Pro.
          </p>
        </div>
      </.card>

      <.notice
        :if={@state == :ended}
        id="trial-ended"
        tone="neutral"
        title="Your free trial has ended"
      >
        It ended {date(@trial.ends_at)}. Pick a pack or Pro below to keep making changes.
      </.notice>

      <.notice
        :if={@state == :refused}
        id="trial-refused"
        tone="warn"
        title="We couldn't start a trial"
      >
        {refusal(@trial.reason)} Packs and Pro below are still available.
      </.notice>

      <.sheet
        id="trial-sheet"
        show={@sheet}
        title={sheet_title(@state)}
        detents={[:fit]}
        on_close={JS.push("close_trial")}
      >
        <.form
          :if={@sheet}
          for={to_form(%{})}
          id="trial-form"
          action={~p"/billing/trial"}
          method="post"
          class="flex flex-col gap-3"
        >
          <p class="text-footnote text-label-2">{sheet_copy(@state, @dollar)}</p>
          <ClayWeb.HumanCheck.field id="trial-human-check" action="trial" />
          <.notice :if={!Clay.Turnstile.available?()} id="trial-unavailable" tone="warn">
            Trials aren't available here yet. Your saved projects stay available.
          </.notice>
          <.button
            id="trial-submit"
            type="submit"
            variant="filled"
            class="self-start"
            disabled={!Clay.Turnstile.available?()}
          >
            {if @state == :verification_required,
              do: "Continue to payment",
              else: "Continue to card check"}
          </.button>
        </.form>
      </.sheet>
    </section>
    """
  end

  defp state(%{paid?: true}, _now), do: :hidden
  defp state(%{trial: nil, eligible?: true}, _now), do: :offer
  defp state(%{trial: nil}, _now), do: :hidden

  defp state(%{trial: %{state: :active} = trial}, now),
    do: if(DateTime.compare(trial.ends_at, now) == :gt, do: :active, else: :ended)

  defp state(%{trial: trial}, _now), do: trial.state

  defp sheet_title(:verification_required), do: "Confirm your card"
  defp sheet_title(_), do: "Start your free trial"

  defp sheet_copy(:verification_required, dollar),
    do:
      "Stripe charges #{dollar} to this card and refunds it after the check. Your trial starts when the check passes."

  defp sheet_copy(_, _),
    do:
      "Stripe saves your card without charging it. Your trial starts when the card is confirmed."

  defp refusal("prepaid_card"), do: "Trials need a credit or debit card, not a prepaid card."
  defp refusal("card_used"), do: "This card has already been used for a trial."
  defp refusal("risk"), do: "Stripe couldn't confirm this card."
  defp refusal("paid_account"), do: "Your account already has a paid allowance."
  defp refusal(_), do: "Stripe couldn't confirm this card."

  defp days_left(ends_at, now) do
    days = ends_at |> DateTime.diff(now) |> Kernel.+(86_399) |> div(86_400) |> max(1)
    if days == 1, do: "1 day left", else: "#{days} days left"
  end

  defp dollars(amount) do
    if Decimal.integer?(amount),
      do: "$" <> (amount |> Decimal.round(0) |> Decimal.to_string(:normal)),
      else: Catalog.money(amount)
  end

  defp date(datetime), do: Calendar.strftime(datetime, "%B %-d")
end
