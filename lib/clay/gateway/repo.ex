defmodule Clay.Gateway.Repo do
  @moduledoc "Gateway database connection, configured independently of the control plane."

  use Ecto.Repo,
    otp_app: :clay,
    adapter: Ecto.Adapters.Postgres

  @impl Ecto.Repo
  def init(_type, config) do
    {:ok,
     config
     |> Keyword.put(:parameters,
       log_error_verbosity: "terse",
       log_parameter_max_length: "0",
       log_parameter_max_length_on_error: "0"
     )
     |> Keyword.put(:after_connect, {__MODULE__, :check_role!, []})}
  end

  @doc "The gateway login: `clay_gateway`, or a per-database name in tests so concurrent runs cannot share it."
  def role, do: Application.get_env(:clay, :gateway_role, "clay_gateway")

  def check_role!(connection) do
    result =
      Postgrex.query!(
        connection,
        """
        SELECT current_user,
          session_user <> current_user
          OR r.rolsuper OR r.rolcreatedb OR r.rolcreaterole OR r.rolreplication OR r.rolbypassrls
          OR EXISTS (SELECT FROM pg_auth_members WHERE member = r.oid)
          OR has_database_privilege(current_database(), 'CREATE,TEMP')
          OR EXISTS (
            SELECT FROM pg_namespace n
            WHERE n.nspname NOT IN ('pg_catalog', 'information_schema')
              AND n.nspname NOT LIKE 'pg_toast%' AND n.nspname NOT LIKE 'pg_temp%'
              AND has_schema_privilege(n.oid, 'CREATE')
          )
          OR EXISTS (
            SELECT FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
            WHERE n.nspname NOT IN ('pg_catalog', 'information_schema')
              AND n.nspname NOT LIKE 'pg_toast%' AND n.nspname NOT LIKE 'pg_temp%'
              AND (
                (c.relkind IN ('r', 'p', 'v', 'm', 'f') AND (
                  has_table_privilege(c.oid, 'INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')
                  OR has_any_column_privilege(c.oid, 'INSERT,UPDATE,REFERENCES')
                  OR (c.oid <> 'public.worker_commands'::regclass AND (
                    has_table_privilege(c.oid, 'SELECT') OR has_any_column_privilege(c.oid, 'SELECT')
                  ))
                ))
                OR (c.relkind = 'S' AND has_sequence_privilege(c.oid, 'USAGE,SELECT,UPDATE'))
              )
          )
          OR EXISTS (
            SELECT FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
            WHERE n.nspname NOT IN ('pg_catalog', 'information_schema')
              AND n.nspname NOT LIKE 'pg_toast%' AND n.nspname NOT LIKE 'pg_temp%'
              AND has_function_privilege(p.oid, 'EXECUTE')
              AND (NOT p.prosecdef OR p.proowner = r.oid OR p.oid NOT IN (
                'public.reserve(uuid,uuid,uuid,numeric,bigint,boolean)'::regprocedure,
                'public.settle(uuid,uuid,numeric,bigint,text)'::regprocedure,
                'public.session_state(uuid)'::regprocedure,
                'public.session_credential(uuid)'::regprocedure,
                'public.consume_bootstrap(bytea,text)'::regprocedure,
                'public.screen_request(uuid)'::regprocedure,
                'public.record_screen_decision(uuid,jsonb)'::regprocedure,
                'public.append_worker_event(uuid,bigint,text,text)'::regprocedure
              ))
          )
          OR NOT has_table_privilege('public.worker_commands', 'SELECT')
          OR EXISTS (
            SELECT FROM unnest(ARRAY[
              'public.reserve(uuid,uuid,uuid,numeric,bigint,boolean)'::regprocedure,
              'public.settle(uuid,uuid,numeric,bigint,text)'::regprocedure,
              'public.session_state(uuid)'::regprocedure,
              'public.session_credential(uuid)'::regprocedure,
              'public.consume_bootstrap(bytea,text)'::regprocedure,
              'public.screen_request(uuid)'::regprocedure,
              'public.record_screen_decision(uuid,jsonb)'::regprocedure,
              'public.append_worker_event(uuid,bigint,text,text)'::regprocedure
            ]) f WHERE NOT has_function_privilege(f, 'EXECUTE')
          )
        FROM pg_roles r WHERE rolname = current_user
        """,
        []
      )

    unless result.rows == [[role(), false]] do
      raise "Gateway Repo requires a nonprivileged #{role()} login"
    end

    :ok
  end
end
