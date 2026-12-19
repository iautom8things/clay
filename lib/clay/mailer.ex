defmodule Clay.Mailer do
  @moduledoc """
  Clay's mail. On AWS it goes through `Clay.Mailer.SES`, signed with the
  instance role's keys.
  """
  use Swoosh.Mailer, otp_app: :clay
  import Swoosh.Email

  @doc "A new email from Clay."
  def email(recipient, title) do
    new()
    |> to(recipient)
    |> from({"Clay", Application.fetch_env!(:clay, :mail_from)})
    |> subject(title)
  end
end
