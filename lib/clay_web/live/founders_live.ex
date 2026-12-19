defmodule ClayWeb.FoundersLive do
  use ClayWeb, :live_view

  alias Clay.{Reservations, Turnstile}

  @impl Phoenix.LiveView
  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       page_title: "Parts that fit your stuff",
       form: to_form(Reservations.change(), as: :reservation),
       site_key: Turnstile.site_key(),
       available: Turnstile.available?(),
       saving: false,
       reserved: false,
       error: nil
     )}
  end

  @impl Phoenix.LiveView
  def handle_event("reserve_founder", _params, %{assigns: %{saving: true}} = socket),
    do: {:noreply, socket}

  def handle_event("reserve_founder", _params, %{assigns: %{reserved: true}} = socket),
    do: {:noreply, socket}

  def handle_event("reserve_founder", params, socket) do
    if socket.assigns.available and Turnstile.available?() do
      reserve(params, socket)
    else
      {:noreply, assign(socket, available: false)}
    end
  end

  defp reserve(params, socket) do
    attrs = Map.get(params, "reservation", %{})
    changeset = Reservations.change(attrs)

    if changeset.valid? do
      token = Map.get(params, "cf-turnstile-response", "")

      {:noreply,
       socket
       |> assign(saving: true, error: nil, form: to_form(changeset, as: :reservation))
       |> start_async(:reserve, fn ->
         with :ok <- Turnstile.verify(token), do: Reservations.reserve(attrs)
       end)}
    else
      {:noreply,
       socket
       |> assign(form: to_form(%{changeset | action: :insert}, as: :reservation), error: nil)
       |> push_event("reset-turnstile", %{})}
    end
  end

  @impl Phoenix.LiveView
  def handle_async(:reserve, {:ok, :ok}, socket) do
    {:noreply, assign(socket, saving: false, reserved: true)}
  end

  def handle_async(:reserve, {:ok, {:error, :challenge}}, socket) do
    {:noreply,
     failed(socket, "The human check didn't complete. Try it again, then join the list.")}
  end

  def handle_async(:reserve, _result, socket) do
    {:noreply, failed(socket, "We couldn't save your place. Please try again.")}
  end

  defp failed(socket, message) do
    socket
    |> assign(saving: false, error: message)
    |> push_event("reset-turnstile", %{})
  end

  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash}>
      <div id="founders" class="mx-auto max-w-5xl px-gutter py-6 lg:py-10">
        <header class="flex items-center justify-between gap-4">
          <span class="inline-flex items-center gap-2 text-headline font-display">
            <.glyph name="k-clay" class="size-6 text-tint-text" /> Clay
          </span>
          <.badge>Hosted beta in the making</.badge>
        </header>
        <div class="grid gap-8 py-8 lg:grid-cols-2 lg:gap-12 lg:py-12">
          <section aria-labelledby="founder-title" class="flex flex-col gap-5">
            <p class="text-footnote text-tint-text">For the workshop you actually have</p>
            <h1 id="founder-title" class="text-large-title font-display">
              Parts that fit your stuff.
            </h1>
            <p class="text-body text-label-2">
              Photograph your tools on the Clay mat, tell Clay what you need, and print a
              holder, bin or insert that fits your printer and your wall. Every design stays editable.
            </p>
            <div class="flex flex-wrap gap-2">
              <.button id="founder-gallery" href={~p"/gallery"} variant="tinted" icon="hero-play">
                Explore the free gallery
              </.button>
              <.button id="founder-fit-coupon" href={~p"/fit-coupon"} variant="plain">
                Fit coupon and mat
              </.button>
            </div>
            <.group class="hidden lg:block">
              <.list_row
                title="A home for every tool"
                subtitle="French cleats, Gridfinity bins and drawer inserts."
              >
                <:leading><.glyph name="hero-squares-2x2" class="size-6 text-tint-text" /></:leading>
              </.list_row>
              <.list_row
                title="Keep making it yours"
                subtitle="Adjust dimensions and download your parts again."
              >
                <:leading>
                  <.glyph name="hero-adjustments-horizontal" class="size-6 text-tint-text" />
                </:leading>
              </.list_row>
            </.group>
          </section>
          <section aria-labelledby="reservation-title">
            <.card variant="on_canvas">
              <div class="flex flex-col gap-4">
                <h2 id="reservation-title" class="text-title-2 font-display">Be a Founding Maker</h2>
                <p class="text-body text-label-2">
                  Help shape Clay with your real workshop projects.
                  Founding seats open the day the hosted beta does.
                </p>
                <div
                  :if={@reserved}
                  id="reservation-success"
                  role="status"
                  class="flex flex-col gap-3"
                >
                  <.notice tone="pass" icon="hero-check-circle-mini">You're on the list</.notice>
                  <p class="text-body text-label-2">
                    Your confirmation email is on its way. We'll email you when founding seats open.
                  </p>
                </div>
                <.form
                  :if={!@reserved}
                  for={@form}
                  id="reservation-form"
                  phx-submit="reserve_founder"
                  class="flex flex-col gap-3"
                >
                  <label for="reservation-email" class="text-headline">Email address</label>
                  <.text_field
                    field={@form[:email]}
                    id="reservation-email"
                    type="email"
                    label="Email address"
                    placeholder="you@example.com"
                    autocomplete="email"
                    autocapitalize="none"
                    spellcheck="false"
                    maxlength="254"
                    required
                  />
                  <div
                    :if={@available}
                    id="reservation-turnstile"
                    phx-hook="Turnstile"
                    phx-update="ignore"
                    data-sitekey={@site_key}
                  >
                    <div data-widget></div>
                    <input type="hidden" name="cf-turnstile-response" value="" />
                    <p data-challenge-status role="status" class="text-footnote text-label-2">
                      Loading the human check…
                    </p>
                    <.button type="button" data-retry hidden variant="plain">
                      Retry human check
                    </.button>
                  </div>
                  <.notice :if={!@available} tone="warn" id="reservation-unavailable">
                    The list isn't open here yet. Please check back soon.
                  </.notice>
                  <.notice :if={@error} id="reservation-error" tone="fail" role="alert">
                    {@error}
                  </.notice>
                  <.button
                    id="reserve-founder"
                    type="submit"
                    variant="filled"
                    size="lg"
                    block
                    loading={@saving}
                    disabled={!@available || @saving}
                  >
                    {if @saving, do: "Saving your place…", else: "Join the free reservation list"}
                  </.button>
                </.form>
                <p class="text-footnote text-label-2">
                  No payment. No account. Joining records your interest, not a guaranteed seat.
                  We use your email for this list and its launch updates.
                </p>
              </div>
            </.card>
          </section>
        </div>
        <section id="founder-trust" aria-labelledby="trust-title" class="flex flex-col gap-4 pb-8">
          <h2 id="trust-title" class="text-title-2 font-display">Built around trust</h2>
          <p class="text-body text-label-2">
            We're building a hosted beta with private projects, isolated design sessions and
            clear spending limits. These are launch requirements, and we're still verifying them.
            Seats will only go on sale once our security and legal checks pass.
          </p>
          <p class="text-body text-label-2">
            Your parts stay yours. Clay's plan keeps your own project downloads available even
            if you stop subscribing. Founders will start with US adults only.
          </p>
        </section>
      </div>
    </Layouts.app>
    """
  end
end
