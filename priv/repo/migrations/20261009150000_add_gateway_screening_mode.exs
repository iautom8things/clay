defmodule Clay.Repo.Migrations.AddGatewayScreeningMode do
  use Ecto.Migration

  # The gateway gets its own mode, shadow until its stops have a card and a
  # release. `mode` stays chat's.
  def up do
    alter table(:screening_policies) do
      add :gateway_mode, :text, null: false, default: "shadow"
    end

    create constraint(:screening_policies, :valid_gateway_mode,
             check: "gateway_mode IN ('shadow', 'enforce')"
           )

    execute screen_request("p.gateway_mode")
  end

  def down do
    execute screen_request("p.mode")
    drop constraint(:screening_policies, :valid_gateway_mode)

    alter table(:screening_policies) do
      remove :gateway_mode
    end
  end

  defp screen_request(mode) do
    """
    CREATE OR REPLACE FUNCTION public.screen_request(request uuid) RETURNS jsonb
    LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog, public AS $$
      SELECT jsonb_build_object(
        'hashes', s.screened_input_hashes,
        'policy_hash', s.screened_policy_hash,
        'mode', coalesce(#{mode}, 'shadow'),
        'fail_closed', coalesce(p.fail_closed, ARRAY['prohibited_weapons', 'sexual_content_involving_minors']),
        'account_kind', CASE WHEN EXISTS (
          SELECT FROM public.billing_founders f WHERE f.tenant_id = s.tenant_id AND f.paid
        ) THEN 'founder' ELSE 'trial' END
      ) FROM public.usage_reservations r JOIN public.sessions s ON s.id = r.session_id
      LEFT JOIN public.screening_policies p ON p.id = 1 WHERE r.id = request
    $$;
    """
  end
end
