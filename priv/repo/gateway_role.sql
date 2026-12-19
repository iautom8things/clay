DO $$
BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'clay_gateway') THEN
    CREATE ROLE clay_gateway LOGIN;
  END IF;
  IF EXISTS (SELECT FROM pg_auth_members m JOIN pg_roles r ON r.oid = m.member
             WHERE r.rolname = 'clay_gateway') THEN
    RAISE EXCEPTION 'clay_gateway must not belong to another role';
  END IF;
END $$;
-- next

ALTER ROLE clay_gateway LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS NOINHERIT;
-- next
REVOKE ALL ON SCHEMA public FROM PUBLIC, clay_gateway;
-- next
GRANT USAGE ON SCHEMA public TO clay_gateway;
-- next
REVOKE ALL ON ALL TABLES IN SCHEMA public FROM PUBLIC, clay_gateway;
-- next
REVOKE ALL ON ALL SEQUENCES IN SCHEMA public FROM PUBLIC, clay_gateway;
-- next
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA public FROM PUBLIC, clay_gateway;
-- next
ALTER DEFAULT PRIVILEGES IN SCHEMA public REVOKE ALL ON TABLES FROM PUBLIC, clay_gateway;
-- next
ALTER DEFAULT PRIVILEGES IN SCHEMA public REVOKE ALL ON SEQUENCES FROM PUBLIC, clay_gateway;
-- next
ALTER DEFAULT PRIVILEGES REVOKE EXECUTE ON FUNCTIONS FROM PUBLIC, clay_gateway;
-- next

DO $$
BEGIN
  EXECUTE format('REVOKE ALL ON DATABASE %I FROM clay_gateway', current_database());
  EXECUTE format('REVOKE TEMPORARY ON DATABASE %I FROM PUBLIC', current_database());
  EXECUTE format('GRANT CONNECT ON DATABASE %I TO clay_gateway', current_database());
END $$;
-- next

GRANT SELECT ON public.worker_commands TO clay_gateway;
-- next
GRANT EXECUTE ON FUNCTION public.reserve(uuid, uuid, uuid, numeric, bigint, boolean),
  public.settle(uuid, uuid, numeric, bigint, text),
  public.session_state(uuid),
  public.session_credential(uuid),
  public.consume_bootstrap(bytea, text),
  public.screen_request(uuid),
  public.record_screen_decision(uuid, jsonb),
  public.append_worker_event(uuid, bigint, text, text) TO clay_gateway;
-- next
GRANT SET ON PARAMETER log_error_verbosity, log_parameter_max_length,
  log_parameter_max_length_on_error TO clay_gateway;
