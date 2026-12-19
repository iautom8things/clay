defmodule ClayWeb.ChatOnly do
  @moduledoc """
  Hosted Clay changes a project only through the chat. The promoted
  checkpoint is a hosted project's only copy and control shows a mirror of
  it, so `ClayWeb.ProjectLive` refuses its own edits, renders and jobs, and
  the controls that send them show disabled with `hint/0`. Copy that names
  the agent takes `agent_name/0`, so hosted it is Clay, as the hint says.

  Local Clay is unchanged: `fieldset/1` renders its content as it is,
  `hint_notice/1` renders nothing and the agent is Claude.
  """
  use ClayWeb, :html

  @hint "Ask Clay in the chat to change this."

  @doc "The words a refused edit and its disabled control show."
  def hint, do: @hint

  @doc "Whether this page's edits go through the chat alone."
  def on?, do: Clay.Hosted.enabled?()

  @doc "The agent's name in the page's copy: Clay hosted, Claude locally."
  def agent_name, do: if(on?(), do: "Clay", else: "Claude")

  @doc "The hint as an inline notice, hosted only. `text` words it for its place."
  attr :id, :string, required: true
  attr :text, :string, default: @hint
  attr :class, :any, default: nil

  def hint_notice(assigns) do
    assigns = assign(assigns, :on, on?())

    ~H"""
    <.notice :if={@on} id={@id} tone="note" icon="hero-chat-bubble-left-right" class={@class}>
      {@text}
    </.notice>
    """
  end

  @doc """
  Hosted, its content inside a disabled `<fieldset>`, which disables every
  input and button in it; `class` styles the fieldset. Locally, the content
  alone.
  """
  attr :class, :any, default: nil
  attr :disabled, :boolean, default: false
  slot :inner_block, required: true

  def fieldset(assigns) do
    assigns = assign(assigns, :on, on?() or assigns.disabled)

    ~H"""
    <fieldset :if={@on} disabled class={["chat-only", @class]}>{render_slot(@inner_block)}</fieldset>
    <%= if !@on do %>
      {render_slot(@inner_block)}
    <% end %>
    """
  end
end
