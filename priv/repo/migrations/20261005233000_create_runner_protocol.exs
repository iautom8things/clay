defmodule Clay.Repo.Migrations.CreateRunnerProtocol do
  use Ecto.Migration

  def up do
    alter table(:sessions) do
      add :worker_event_seq, :bigint, null: false, default: 0
      add :worker_command_seq, :bigint, null: false, default: 0
      add :worker_command_ack, :bigint, null: false, default: 0
    end

    for name <- [:worker_commands, :worker_events] do
      create table(name, primary_key: false) do
        add :session_id, references(:sessions, type: :binary_id, on_delete: :delete_all),
          null: false,
          primary_key: true

        add :seq, :bigint, null: false, primary_key: true
        add :kind, :text, null: false
        add :payload, :map, null: false
        timestamps(type: :utc_datetime_usec, updated_at: false)
      end
    end

    create constraint(:worker_commands, :worker_commands_kind,
             check: "kind IN ('turn', 'checkpoint', 'stop')"
           )

    create constraint(:worker_events, :worker_events_kind,
             check:
               "kind IN ('progress', 'chat', 'artifact', 'checkpoint', 'turn_completed', 'stopped', 'command_ack')"
           )

    execute """
    CREATE FUNCTION public.session_state(session uuid) RETURNS jsonb
    LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog, public AS $$
      SELECT jsonb_build_object(
        'tenant_id', tenant_id, 'project_id', project_id, 'session_id', id,
        'task_arn', task_arn, 'source_ip', source_ip,
        'expires_at', extract(epoch FROM lease_expires_at)::bigint,
        'reservation_id', reservation_id, 'image_digest', image_digest,
        'tool_profile', tool_profile, 'event_seq', worker_event_seq,
        'command_ack', worker_command_ack
      ) FROM public.sessions
      WHERE id = session AND state = 'active' AND lease_expires_at AT TIME ZONE 'UTC' > clock_timestamp()
    $$;
    """

    execute """
    CREATE FUNCTION public.append_worker_event(session uuid, sequence bigint, event_kind text, body text)
    RETURNS bigint LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public AS $$
    DECLARE current_seq bigint; ack bigint; command bigint; event_body jsonb;
    BEGIN
      IF body IS NULL OR octet_length(body) > 65536 THEN
        RAISE EXCEPTION 'invalid_payload' USING ERRCODE = 'P0001';
      END IF;
      BEGIN
        event_body := body::jsonb;
      EXCEPTION WHEN untranslatable_character OR invalid_text_representation THEN
        RAISE EXCEPTION 'invalid_payload' USING ERRCODE = 'P0001';
      END;
      IF jsonb_typeof(event_body) <> 'object' THEN
        RAISE EXCEPTION 'invalid_payload' USING ERRCODE = 'P0001';
      END IF;
      SELECT worker_event_seq, worker_command_ack INTO current_seq, ack
      FROM public.sessions WHERE id = session AND state = 'active'
        AND lease_expires_at AT TIME ZONE 'UTC' > clock_timestamp() FOR UPDATE;
      IF NOT FOUND THEN RAISE EXCEPTION 'inactive_session' USING ERRCODE = 'P0001'; END IF;
      IF sequence <= current_seq THEN
        IF EXISTS (SELECT 1 FROM public.worker_events WHERE session_id = session
                   AND seq = sequence AND kind = event_kind AND payload = event_body) THEN
          RETURN sequence;
        END IF;
        RAISE EXCEPTION 'sequence_conflict' USING ERRCODE = 'P0001';
      END IF;
      IF sequence <> current_seq + 1 THEN
        RAISE EXCEPTION 'sequence_gap' USING ERRCODE = 'P0001';
      END IF;
      IF event_kind = 'command_ack' THEN
        IF jsonb_typeof(event_body->'command_seq') IS DISTINCT FROM 'number'
           OR (event_body->>'command_seq') !~ '^[1-9][0-9]*$' THEN
          RAISE EXCEPTION 'invalid_command_ack' USING ERRCODE = 'P0001';
        END IF;
        command := (event_body->>'command_seq')::bigint;
        IF command <> ack + 1 OR NOT EXISTS (
          SELECT 1 FROM public.worker_commands WHERE session_id = session AND seq = command
        ) THEN RAISE EXCEPTION 'invalid_command_ack' USING ERRCODE = 'P0001'; END IF;
        UPDATE public.sessions SET worker_command_ack = command WHERE id = session;
      END IF;
      INSERT INTO public.worker_events(session_id, seq, kind, payload, inserted_at)
      VALUES (session, sequence, event_kind, event_body, clock_timestamp() AT TIME ZONE 'UTC');
      UPDATE public.sessions SET worker_event_seq = sequence WHERE id = session;
      PERFORM pg_notify('worker_events', session::text);
      RETURN sequence;
    END
    $$;
    """

    execute """
    CREATE FUNCTION public.notify_worker_command() RETURNS trigger
    LANGUAGE plpgsql SET search_path = pg_catalog, public AS $$
    BEGIN
      PERFORM pg_notify('worker_commands', NEW.session_id::text);
      RETURN NEW;
    END
    $$;
    """

    execute """
    CREATE TRIGGER worker_command_inserted AFTER INSERT ON public.worker_commands
    FOR EACH ROW EXECUTE FUNCTION public.notify_worker_command();
    """

    execute "REVOKE ALL ON FUNCTION public.session_state(uuid) FROM PUBLIC"

    execute "REVOKE ALL ON FUNCTION public.append_worker_event(uuid, bigint, text, text) FROM PUBLIC"
  end

  def down do
    execute "DROP TRIGGER worker_command_inserted ON public.worker_commands"
    execute "DROP FUNCTION public.notify_worker_command()"
    execute "DROP FUNCTION public.append_worker_event(uuid, bigint, text, text)"
    execute "DROP FUNCTION public.session_state(uuid)"
    drop table(:worker_events)
    drop table(:worker_commands)

    alter table(:sessions) do
      remove :worker_event_seq
      remove :worker_command_seq
      remove :worker_command_ack
    end
  end
end
