defmodule Clay.Repo.Migrations.DropHostedTables do
  use Ecto.Migration

  # Hosted Clay is cancelled, so its tables, functions and columns go. They must be
  # empty: the migration stops before it drops anything that holds a row.
  # kill_switch stays, because its own migration seeded a row in it.
  @tables ~w(billing_checkouts billing_customers billing_events billing_founders
             billing_invoices billing_trial_markers billing_trials byo_credentials checkpoints
             fit_claims ledger_entries private_chat_entries project_mirrors reservations
             sandbox_attempts sandbox_terminals screen_decisions screening_audit_events
             screening_policies sessions subscriptions usage_accounts usage_allocations
             usage_breaker_days usage_grants usage_reservations usage_resources usage_sessions
             worker_commands worker_event_consumers worker_event_cursors worker_events)

  @columns [
    chat_events: ~w(hold_reason),
    projects: ~w(checkpoint_sha256 storage_lease_token storage_lease_session_id
                 storage_lease_expires_at),
    tenants: ~w(deletion_requested_at purge_after)
  ]

  @functions ~w(append_worker_event clear_sealed_credential consume_bootstrap
                notify_worker_command record_screen_decision release reserve screen_request
                session_credential session_state settle usage_grant usage_resource)

  # pg_dump of what `up` drops, one statement per "-- next".
  @sql Path.expand("../hosted_tables.sql", __DIR__)
  @external_resource @sql

  def up do
    for table <- @tables, do: refuse_rows(table, "true")

    for {table, columns} <- @columns,
        do: refuse_rows(table, "num_nonnulls(#{Enum.join(columns, ", ")}) > 0")

    execute "DROP TABLE #{Enum.map_join(@tables, ", ", &"public.#{&1}")}"
    execute "DROP FUNCTION #{Enum.map_join(@functions, ", ", &"public.#{&1}")}"
    execute "DROP INDEX public.chat_events_staged_upload_key"

    for {table, columns} <- @columns,
        do: execute("ALTER TABLE public.#{table} #{Enum.map_join(columns, ", ", &"DROP #{&1}")}")
  end

  def down do
    alter table(:chat_events), do: add(:hold_reason, :text)

    alter table(:projects) do
      add :checkpoint_sha256, :text
      add :storage_lease_token, :uuid
      add :storage_lease_session_id, :uuid
      add :storage_lease_expires_at, :utc_datetime_usec
    end

    create constraint(:projects, :storage_lease_complete,
             check:
               "(storage_lease_token IS NULL AND storage_lease_session_id IS NULL AND storage_lease_expires_at IS NULL) OR (storage_lease_token IS NOT NULL AND storage_lease_session_id IS NOT NULL AND storage_lease_expires_at IS NOT NULL)"
           )

    alter table(:tenants) do
      add :deletion_requested_at, :utc_datetime_usec
      add :purge_after, :utc_datetime_usec
    end

    # The functions come first in the file and name tables that come later.
    execute "SET LOCAL check_function_bodies = false"
    @sql |> File.read!() |> String.split("-- next\n") |> Enum.each(&execute/1)
  end

  defp refuse_rows(table, condition) do
    execute """
    DO $$ BEGIN
      IF EXISTS (SELECT 1 FROM public.#{table} WHERE #{condition}) THEN
        RAISE EXCEPTION '#{table} holds hosted data; nothing was dropped';
      END IF;
    END $$
    """
  end
end
