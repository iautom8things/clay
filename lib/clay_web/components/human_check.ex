defmodule ClayWeb.HumanCheck do
  @moduledoc "The shared Turnstile form field, including loading and retry states."
  use ClayWeb, :html

  attr :id, :string, required: true
  attr :action, :string, required: true
  attr :available, :boolean, default: nil
  attr :site_key, :string, default: nil

  def field(assigns) do
    assigns =
      assign(assigns,
        available:
          if(is_nil(assigns.available), do: Clay.Turnstile.available?(), else: assigns.available),
        site_key: assigns.site_key || Clay.Turnstile.site_key()
      )

    ~H"""
    <div
      :if={@available}
      id={@id}
      phx-hook="Turnstile"
      phx-update="ignore"
      data-sitekey={@site_key}
      data-action={@action}
    >
      <div data-widget class="min-h-16"></div>
      <input type="hidden" name="cf-turnstile-response" value="" />
      <p data-challenge-status role="status" class="text-footnote text-label-2">
        Loading the human check…
      </p>
      <.button id={@id <> "-retry"} type="button" data-retry hidden variant="plain">
        Retry human check
      </.button>
    </div>
    """
  end
end
