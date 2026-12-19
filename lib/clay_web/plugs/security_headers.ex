defmodule ClayWeb.Plugs.SecurityHeaders do
  @moduledoc """
  Phoenix's secure browser headers with Clay's Content-Security-Policy.

  `:app` pages load images and data only from Clay, the download origin and
  inline sources, so text that reaches the page (an agent's reply) cannot make
  the browser contact another host. Scripts may also POST hosted uploads to the
  upload bucket. `:files` responses get a sandbox: a project file opened as a
  page runs no script on the app origin.
  """
  @behaviour Plug

  import Phoenix.Controller, only: [put_secure_browser_headers: 2]

  @turnstile "https://challenges.cloudflare.com"

  @impl Plug
  def init(kind) when kind in [:app, :files], do: kind

  @impl Plug
  def call(conn, kind),
    do: put_secure_browser_headers(conn, %{"content-security-policy" => policy(kind)})

  @doc "The Content-Security-Policy for `:app` pages or `:files` responses."
  def policy(:app) do
    downloads = List.wrap(Clay.Downloads.origin())
    uploads = List.wrap(Clay.Uploads.origin())

    Enum.join(
      [
        "base-uri 'self'",
        "frame-ancestors 'self'",
        "object-src 'none'",
        Enum.join(["img-src 'self' data: blob:" | downloads], " "),
        Enum.join(["connect-src 'self' data: blob:", @turnstile | downloads ++ uploads], " ")
      ],
      "; "
    )
  end

  def policy(:files), do: "sandbox; default-src 'none'; frame-ancestors 'self'"
end
