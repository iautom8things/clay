defmodule Clay.Accounts.UserNotifier do
  import Swoosh.Email

  def deliver_login_instructions(user, url) do
    subject = if user.confirmed_at, do: "Sign in to Clay", else: "Confirm your Clay account"

    email =
      user.email
      |> Clay.Mailer.email(subject)
      |> text_body("""
      #{subject}

      Open this link, then choose Sign in:
      #{url}

      This link works once and expires in 15 minutes.
      If you didn't request it, you can ignore this email.
      """)

    with {:ok, _metadata} <- Clay.Mailer.deliver(email), do: {:ok, email}
  end
end
