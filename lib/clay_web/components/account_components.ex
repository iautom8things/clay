defmodule ClayWeb.AccountComponents do
  @moduledoc "The shared Kiln frame for email sign-in."
  use ClayWeb, :html

  attr :title, :string, required: true
  attr :subtitle, :string, required: true
  slot :inner_block, required: true
  slot :footer

  def frame(assigns) do
    ~H"""
    <div class="mx-auto flex min-h-dvh w-full max-w-md flex-col justify-center gap-8 px-gutter py-8">
      <div class="flex items-center gap-3 text-headline">
        <span class="projects-logo"><.glyph name="k-clay" class="size-5" /></span> Clay
      </div>
      <section aria-labelledby="account-title" class="space-y-6">
        <div class="space-y-2">
          <h1 id="account-title" class="text-large-title">{@title}</h1>
          <p class="text-body text-label-2">{@subtitle}</p>
        </div>
        {render_slot(@inner_block)}
      </section>
      <div class="text-footnote text-label-2">{render_slot(@footer)}</div>
    </div>
    """
  end

  attr :email, :string, default: nil

  def sent(assigns) do
    ~H"""
    <.notice id="email-sent" tone="note" icon="hero-envelope">
      <div class="space-y-2">
        <p class="text-headline">Check your email</p>
        <p :if={@email}>We sent a sign-in link to<br /><span class="break-all">{@email}</span></p>
        <p :if={!@email}>If this email has a Clay account, a sign-in link is on its way.</p>
        <p>The link works once and expires in 15 minutes. Check spam too.</p>
      </div>
    </.notice>
    """
  end
end
