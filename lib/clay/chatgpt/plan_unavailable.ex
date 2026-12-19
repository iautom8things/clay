defmodule Clay.ChatGPT.PlanUnavailable do
  @moduledoc """
  Why a Clay Local turn can't start: the owner's ChatGPT plan can't pay for it.
  `Clay.Agent.Codex.command/4` returns it as its error; the message is for the owner.
  """

  defexception [:reason, :message]

  @impl Exception
  def exception(reason) do
    %__MODULE__{reason: reason, message: describe(reason)}
  end

  defp describe(:unavailable),
    do: "ChatGPT didn't answer when Clay renewed your sign-in. Try again in a moment."

  defp describe(_signed_out), do: "Sign in with ChatGPT on the Usage page to start a turn."
end
