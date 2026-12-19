defmodule Clay.Repo.Migrations.AddGatewayScreeningRelease do
  use Ecto.Migration

  # Gateway stops get a chat card and an operator release. Gateway decisions now key on the
  # project UUID like chat ones, which retention and the card both read;
  # `checks_finished` keeps a release from landing before the final evidence,
  # whose save would quarantine the session again.
  def up do
    alter table(:screen_decisions) do
      add :checks_finished, :boolean, null: false, default: true
    end

    create table(:screening_audit_events) do
      add :action, :text, null: false
      add :decision_id, :bigint
      add :session_id, :uuid
      add :user_id, :uuid
      add :detail, :map, null: false, default: %{}
      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create constraint(:screening_audit_events, :known_action,
             check: "action IN ('release_session', 'policy')"
           )

    create index(:screening_audit_events, [:decision_id])

    execute """
    UPDATE screen_decisions d SET project_slug = s.project_id::text FROM sessions s
    WHERE d.source = 'gateway' AND d.session_id = s.id AND d.project_slug <> s.project_id::text
    """

    execute record_screen_decision(:release)
  end

  def down do
    execute record_screen_decision(:evidence_only)
    drop table(:screening_audit_events)

    alter table(:screen_decisions) do
      remove :checks_finished
    end
  end

  defp record_screen_decision(:release) do
    """
    CREATE OR REPLACE FUNCTION public.record_screen_decision(request uuid, evidence jsonb) RETURNS bigint
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public AS $$
    DECLARE s public.sessions; decision_id bigint;
    BEGIN
      SELECT sessions.* INTO STRICT s FROM public.sessions
      JOIN public.usage_reservations r ON r.session_id = sessions.id WHERE r.id = request
      FOR UPDATE OF sessions;

      INSERT INTO public.screen_decisions (
        project_slug, session_id, request_id, source, text, image_count, mode, account_kind,
        categories, providers, action, review_required, checks_finished, inserted_at
      ) VALUES (
        s.project_id::text, s.id, request, 'gateway', evidence->>'text', (evidence->>'image_count')::integer,
        evidence->>'mode', evidence->>'account_kind', evidence->'categories', evidence->'providers',
        evidence->>'action', (evidence->>'review_required')::boolean,
        coalesce((evidence->>'checks_finished')::boolean, false), clock_timestamp() AT TIME ZONE 'UTC'
      ) ON CONFLICT (request_id) DO UPDATE SET
        categories = EXCLUDED.categories, providers = EXCLUDED.providers,
        action = EXCLUDED.action, review_required = EXCLUDED.review_required,
        checks_finished = EXCLUDED.checks_finished
      RETURNING id INTO decision_id;

      IF evidence->>'action' IN ('block', 'hold') THEN
        UPDATE public.sessions SET state = 'quarantined', updated_at = clock_timestamp() AT TIME ZONE 'UTC'
        WHERE id = s.id AND state = 'active';
        PERFORM pg_notify('gateway_screening', s.project_id::text);
      END IF;
      IF (evidence->>'complete')::boolean THEN
        UPDATE public.sessions SET screened_policy_hash = evidence->>'policy_hash', screened_input_hashes = ARRAY(
          SELECT jsonb_array_elements_text(evidence->'hashes')
        ) WHERE id = s.id;
      END IF;
      RETURN decision_id;
    END $$;
    """
  end

  defp record_screen_decision(:evidence_only) do
    """
    CREATE OR REPLACE FUNCTION public.record_screen_decision(request uuid, evidence jsonb) RETURNS bigint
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
  end
end
