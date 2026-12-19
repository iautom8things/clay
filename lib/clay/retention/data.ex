defmodule Clay.Retention.Data do
  @moduledoc false
  import Ecto.Query
  alias Clay.Repo

  @tenant_tables ~w(fit_claims billing_trials billing_invoices subscriptions billing_founders billing_checkouts billing_customers
    ledger_entries usage_reservations usage_sessions usage_resources usage_grants usage_accounts)
  @project_tables ~w(checkpoints jobs chat_logs chat_events)
  @held_tables ~w(chat_events private_chat_entries screen_decisions)

  def tenant_tables, do: @tenant_tables

  def tenant_query(table, id),
    do: from(r in table, where: r.tenant_id == type(^id, Ecto.UUID))

  def project_query(table, ids),
    do: from(r in table, where: r.project_id in type(^ids, {:array, Ecto.UUID}))

  def history_query(table, ids),
    do: from(r in table, where: r.project_slug in ^ids)

  def rows(query), do: Repo.all(from(r in query, select: fragment("to_jsonb(?)", r)), log: false)

  def project_data(id) do
    queries =
      Enum.map(@project_tables, &{&1, project_query(&1, [id])}) ++
        Enum.map(~w(private_chat_entries screen_decisions), &{&1, history_query(&1, [id])})

    Map.new(queries, fn {table, query} -> {table, rows(query)} end)
  end

  def account_data(tenant_id) do
    records = Map.new(@tenant_tables, &{&1, rows(tenant_query(&1, tenant_id))})
    sessions = tenant_query("sessions", tenant_id)
    session_ids = from(s in sessions, select: s.id)
    reservations = from(r in tenant_query("usage_reservations", tenant_id), select: r.id)

    allocations =
      from(a in "usage_allocations", where: a.reservation_id in subquery(reservations))

    attempts = tenant_query("sandbox_attempts", tenant_id)
    attempt_ids = from(a in attempts, select: a.id)

    records
    |> Map.put("reservations", rows(reservation_query(tenant_id)))
    |> Map.put(
      "sessions",
      Enum.map(
        rows(sessions),
        &Map.drop(&1, ["attempt_token", "source_ip", "bootstrap_token_hash", "sealed_credential"])
      )
    )
    |> Map.put(
      "sandbox_attempts",
      Enum.map(
        rows(attempts),
        &Map.drop(&1, ["bootstrap_ciphertext", "bootstrap_hash", "request"])
      )
    )
    |> Map.put(
      "sandbox_terminals",
      rows(from(t in "sandbox_terminals", where: t.attempt_id in subquery(attempt_ids)))
    )
    |> Map.put("usage_allocations", rows(allocations))
    |> Map.put(
      "byo_credentials",
      Enum.map(
        rows(tenant_query("byo_credentials", tenant_id)),
        &Map.take(&1, ["provider", "inserted_at", "updated_at"])
      )
    )
    |> Map.merge(
      Map.new(~w(worker_events worker_commands), fn table ->
        {table, rows(from(r in table, where: r.session_id in subquery(session_ids)))}
      end)
    )
  end

  def purge(tenant_id, project_ids) do
    jobs = project_query("jobs", project_ids)
    oban_ids = Repo.all(from(j in jobs, select: j.oban_id)) |> Enum.reject(&is_nil/1)
    subscription_ids = Repo.all(from(s in tenant_query("subscriptions", tenant_id), select: s.id))
    attempts = tenant_query("sandbox_attempts", tenant_id)
    attempt_ids = Repo.all(from(a in attempts, select: type(a.id, Ecto.UUID)))
    interest_reservations = reservation_query(tenant_id)

    reservation_ids =
      Repo.all(from(r in interest_reservations, select: r.id)) |> Enum.map(&to_string/1)

    Repo.delete_all(
      from(o in Oban.Job,
        where:
          o.worker != "Clay.Retention.DeletionJob" and
            (o.id in ^oban_ids or o.args["tenant_id"] == ^tenant_id or
               o.args["project_id"] in ^project_ids or o.args["attempt_id"] in ^attempt_ids or
               o.args["subscription_id"] in ^subscription_ids or
               (o.worker == "Clay.Reservations.Confirmation" and
                  fragment("?->>'reservation_id'", o.args) in ^reservation_ids))
      )
    )

    for table <- @project_tables do
      delete_unheld(table, project_query(table, project_ids))
    end

    for table <- ~w(private_chat_entries screen_decisions) do
      delete_unheld(table, history_query(table, project_ids))
    end

    Repo.delete_all(
      from(t in "sandbox_terminals",
        where: t.attempt_id in type(^attempt_ids, {:array, Ecto.UUID})
      )
    )

    Repo.delete_all(attempts)
    Repo.delete_all(tenant_query("sessions", tenant_id))

    reservations = from(r in tenant_query("usage_reservations", tenant_id), select: r.id)

    Repo.delete_all(
      from(a in "usage_allocations", where: a.reservation_id in subquery(reservations))
    )

    for table <- @tenant_tables, do: Repo.delete_all(tenant_query(table, tenant_id))
    Repo.delete_all(interest_reservations)
    Repo.delete_all(tenant_query("projects", tenant_id))
    Repo.delete_all(tenant_query("users", tenant_id))
    Repo.delete_all(from(t in Clay.Accounts.Tenant, where: t.id == ^tenant_id))
    :ok
  end

  defp reservation_query(tenant_id) do
    emails = from(u in tenant_query("users", tenant_id), select: u.email)
    from(r in Clay.Reservations.Reservation, where: r.email in subquery(emails))
  end

  defp delete_unheld(table, query) when table in @held_tables,
    do: Repo.delete_all(from(r in query, where: not r.legal_hold), log: false)

  defp delete_unheld(_table, query), do: Repo.delete_all(query)
end
