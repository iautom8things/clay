defmodule Clay.Repo.Migrations.AddGatewayRequestPolicy do
  use Ecto.Migration

  def up do
    alter table(:sessions) do
      add :payer, :text, null: false, default: "clay"
      add :model, :text, null: false, default: "gpt-6.1-sol"
      add :max_request_credits, :decimal, null: false, default: 25
    end

    create constraint(:sessions, :sessions_payer_check,
             check: "payer IN ('clay', 'byo_api_key', 'openrouter', 'chatgpt_plan')"
           )

    create constraint(:sessions, :sessions_request_credits_check,
             check: "max_request_credits > 0 AND max_request_credits <= 25"
           )

    execute state_function(true)
  end

  def down do
    execute state_function(false)
    drop constraint(:sessions, :sessions_payer_check)
    drop constraint(:sessions, :sessions_request_credits_check)

    alter table(:sessions) do
      remove :payer
      remove :model
      remove :max_request_credits
    end
  end

  defp state_function(policy?) do
    policy =
      if policy?,
        do: ", 'payer', payer, 'model', model, 'max_request_credits', max_request_credits",
        else: ""

    """
    CREATE OR REPLACE FUNCTION public.session_state(session uuid) RETURNS jsonb
    LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog, public AS $$
      SELECT jsonb_build_object(
        'tenant_id', tenant_id, 'project_id', project_id, 'session_id', id,
        'task_arn', task_arn, 'source_ip', source_ip,
        'expires_at', extract(epoch FROM lease_expires_at)::bigint,
        'reservation_id', reservation_id, 'image_digest', image_digest,
        'tool_profile', tool_profile, 'event_seq', worker_event_seq,
        'command_ack', worker_command_ack #{policy}
      ) FROM public.sessions
      WHERE id = session AND state = 'active'
        AND lease_expires_at AT TIME ZONE 'UTC' > clock_timestamp()
    $$;
    """
  end
end
