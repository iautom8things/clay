defmodule Clay.Mailer.SES do
  @moduledoc """
  Swoosh's Amazon SES adapter, signed with the instance role's current keys and
  session token (`Clay.AWS.InstanceRole`). Without usable keys nothing is sent.

  The keys are added here, after Swoosh's `[:swoosh, :deliver]` telemetry has
  taken the mailer's config as metadata, so no handler ever sees them.
  Only `:plug` from `:request_options` reaches Req, as for BYO KMS and
  CloudWatch.
  """
  use Swoosh.Adapter, required_config: [:region], required_deps: [gen_smtp: :mimemail]
  alias Clay.AWS.InstanceRole
  alias Swoosh.Adapters.AmazonSES

  @impl Swoosh.Adapter
  def deliver(email, config) do
    with {:ok, keys} <- InstanceRole.credentials() do
      email =
        email
        |> Swoosh.Email.put_provider_option(:security_token, keys.session_token)
        |> Swoosh.Email.put_private(
          :client_options,
          Keyword.take(config[:request_options] || [], [:plug])
        )

      AmazonSES.deliver(
        email,
        Keyword.merge(config, access_key: keys.access_key_id, secret: keys.secret_access_key)
      )
    end
  end
end
