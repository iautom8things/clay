defmodule ClayWeb.AllowanceComponents do
  @moduledoc "Allowance controls shared by projects and the usage page."
  use ClayWeb, :html
  alias Clay.Billing.Catalog

  attr :state, :map, required: true
  attr :id, :string, default: "allowance-gauge"

  def gauge(assigns) do
    ~H"""
    <.link
      id={@id}
      navigate={~p"/usage"}
      aria-label={Catalog.quantity(@state.balance) <> " remaining. View your allowance."}
      class="flex items-center gap-2 text-footnote text-label-2"
    >
      <.ring value={@state.fraction} label="Design allowance remaining" tone="label" />
      <span>{Catalog.quantity(@state.balance)} left</span>
      <span :if={@state.low?} class="text-tint-text">Add more</span>
    </.link>
    """
  end

  attr :state, :map, required: true
  attr :show_link, :boolean, default: true

  def read_only(assigns) do
    ~H"""
    <div id="allowance-read-only" class="flex flex-col gap-2" role="status">
      <.notice icon="hero-lock-closed-mini">Your projects are read-only</.notice>
      <p class="text-footnote text-label-2">
        Keep viewing and downloading your parts. Add an allowance to make changes.
      </p>
      <.button
        :if={@show_link}
        id="allowance-restore-access"
        navigate={~p"/usage"}
        variant="tinted"
        size="sm"
      >
        See your allowance
      </.button>
    </div>
    """
  end

  attr :pause, :map, required: true

  def pause(assigns) do
    ~H"""
    <div id="allowance-pause" class="flex flex-col gap-2" role="status">
      <.notice tone="warn" icon="hero-pause-mini">Time for a checkpoint</.notice>
      <p id="allowance-saved" class="text-footnote text-label-2">
        <%= cond do %>
          <% @pause["hosted"] -> %>
            Your files are saved as of the design session's last checkpoint.
          <% @pause["revision"] -> %>
            Revision {@pause["revision"]} is saved.
          <% true -> %>
            We couldn't save a revision. Your current files are still here. Try saving again before continuing.
        <% end %>
        <%= case @pause["reason"] do %>
          <% "wall_time" -> %>
            This turn reached 30 minutes.
          <% "session_lease" -> %>
            This turn reached the end of its design session's time.
          <% _ -> %>
            This turn reached its limit of {Catalog.quantity(Catalog.units()["session_ceiling"])}.
        <% end %>
      </p>
      <.button id="allowance-continue" variant="tinted" size="sm" phx-click="allowance_continue">
        {if @pause["hosted"] || @pause["revision"],
          do: "Continue from here",
          else: "Save and continue"}
      </.button>
      <p class="text-caption text-label-2">Continuing starts a new turn with the same limit.</p>
    </div>
    """
  end

  attr :estimate, :any, required: true

  def estimate(assigns) do
    ~H"""
    <div
      id="allowance-estimate"
      class="flex flex-col gap-2"
      role="status"
      phx-mounted={JS.focus(to: "#allowance-confirm")}
    >
      <p class="text-headline">About {Catalog.quantity(@estimate)} for this change</p>
      <p class="text-footnote text-label-2">
        Based on your last turn. Actual use may vary. We'll pause at {Catalog.quantity(
          Catalog.units()["session_ceiling"]
        )} or 30 minutes.
      </p>
      <div class="flex gap-2">
        <.button id="allowance-confirm" variant="tinted" size="sm" phx-click="allowance_confirm">
          Start this change
        </.button>
        <.button id="allowance-cancel" variant="plain" size="sm" phx-click="allowance_cancel">
          Keep editing
        </.button>
      </div>
    </div>
    """
  end
end
