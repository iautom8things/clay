defmodule Clay.Repo.Migrations.AddGatewayScreening do
  use Ecto.Migration

  def up do
    alter table(:sessions) do
      add :screened_input_hashes, {:array, :text}, null: false, default: []
      add :screened_policy_hash, :text
    end

    alter table(:screen_decisions) do
      add :session_id, references(:sessions, type: :uuid, on_delete: :nilify_all)
      add :request_id, :uuid
      add :source, :text, null: false, default: "chat"
      add :image_count, :integer, null: false, default: 0
    end

    create unique_index(:screen_decisions, [:request_id])

    execute """
    CREATE FUNCTION public.screen_request(request uuid) RETURNS jsonb
    LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog, public AS $$
      SELECT jsonb_build_object(
        'hashes', s.screened_input_hashes,
        'policy_hash', s.screened_policy_hash,
        'mode', coalesce(p.mode, 'shadow'),
        'fail_closed', coalesce(p.fail_closed, ARRAY['prohibited_weapons', 'sexual_content_involving_minors']),
        'account_kind', CASE WHEN EXISTS (
          SELECT FROM public.billing_founders f WHERE f.tenant_id = s.tenant_id AND f.paid
        ) THEN 'founder' ELSE 'trial' END
      ) FROM public.usage_reservations r JOIN public.sessions s ON s.id = r.session_id
      LEFT JOIN public.screening_policies p ON p.id = 1 WHERE r.id = request
    $$;
    """

    execute """
    CREATE FUNCTION public.record_screen_decision(request uuid, evidence jsonb) RETURNS bigint
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public AS $$
    DECLARE s public.sessions; decision_id bigint;
    BEGIN
      SELECT sessions.* INTO STRICT s FROM public.sessions
      JOIN public.usage_reservations r ON r.session_id = sessions.id WHERE r.id = request
      FOR UPDATE OF sessions;

      INSERT INTO public.screen_decisions (
        project_slug, session_id, request_id, source, text, image_count, mode, account_kind,
        categories, providers, action, review_required, inserted_at
      ) VALUES (
        coalesce((SELECT slug FROM public.projects WHERE id = s.project_id), s.project_id::text),
        s.id, request, 'gateway', evidence->>'text', (evidence->>'image_count')::integer,
        evidence->>'mode', evidence->>'account_kind', evidence->'categories', evidence->'providers',
        evidence->>'action', (evidence->>'review_required')::boolean, clock_timestamp() AT TIME ZONE 'UTC'
      ) ON CONFLICT (request_id) DO UPDATE SET
        categories = EXCLUDED.categories, providers = EXCLUDED.providers,
        action = EXCLUDED.action, review_required = EXCLUDED.review_required
      RETURNING id INTO decision_id;

      IF evidence->>'action' IN ('block', 'hold') THEN
        UPDATE public.sessions SET state = 'quarantined', updated_at = clock_timestamp() AT TIME ZONE 'UTC'
        WHERE id = s.id AND state = 'active';
      END IF;
      IF (evidence->>'complete')::boolean THEN
        UPDATE public.sessions SET screened_policy_hash = evidence->>'policy_hash', screened_input_hashes = ARRAY(
          SELECT jsonb_array_elements_text(evidence->'hashes')
        ) WHERE id = s.id;
      END IF;
      RETURN decision_id;
    END $$;
    """

    execute "REVOKE ALL ON FUNCTION public.screen_request(uuid), public.record_screen_decision(uuid,jsonb) FROM PUBLIC"
  end

  def down do
    execute "DROP FUNCTION public.record_screen_decision(uuid,jsonb)"
    execute "DROP FUNCTION public.screen_request(uuid)"
    drop index(:screen_decisions, [:request_id])

    alter table(:screen_decisions) do
      remove :session_id
      remove :request_id
      remove :source
      remove :image_count
    end

    alter table(:sessions) do
      remove :screened_input_hashes
      remove :screened_policy_hash
    end
  end
end
