defmodule Clay.Billing.Grants do
  @moduledoc false
  import Ecto.Query
  alias Clay.{Repo, Usage}
  alias Clay.Usage.{Account, Grant}
  alias Clay.Billing.{Customer, Invoice}

  def pack(checkout, reference, start) do
    finish = DateTime.shift(start, month: checkout.offer["months"])

    if is_nil(Repo.get_by(Grant, tenant_id: checkout.tenant_id, reference: reference)) do
      configure(checkout.tenant_id, :credits, start, DateTime.shift(start, month: 1))
    end

    insert(checkout.tenant_id, "top_up", reference, checkout.offer["credits"], start, finish)

    insert(
      checkout.tenant_id,
      "pack_fit",
      "fit:" <> reference,
      checkout.offer["fit_credits"],
      start,
      finish
    )
  end

  def subscription(checkout, %Invoice{} = invoice, active?) do
    periods =
      periods(
        checkout.offer["months"],
        invoice.service_start,
        invoice.service_end,
        invoice.anchor
      )

    if active?, do: activate(checkout.tenant_id, invoice.subscription_id, periods)

    if is_nil(Repo.get(Account, checkout.tenant_id)),
      do: configure(checkout.tenant_id, :free, invoice.service_start, invoice.service_end)

    for {{begins, ends}, month} <- Enum.with_index(periods) do
      reference = "invoice:#{invoice.id}:#{month}"
      insert(checkout.tenant_id, "allowance", reference, checkout.offer["credits"], begins, ends)

      insert(
        checkout.tenant_id,
        "fit",
        "fit:" <> reference,
        checkout.offer["fit_credits"],
        begins,
        ends
      )
    end
  end

  def trial(tenant, reference, credits, start, finish),
    do: insert(tenant, "trial", reference, credits, start, finish)

  def reschedule(checkout, invoice) do
    Repo.one!(from a in Account, where: a.tenant_id == ^checkout.tenant_id, lock: "FOR UPDATE")

    periods =
      periods(
        checkout.offer["months"],
        invoice.service_start,
        invoice.service_end,
        invoice.anchor
      )

    for {{begins, ends}, month} <- Enum.with_index(periods) do
      reference = "invoice:#{invoice.id}:#{month}"

      Repo.update_all(
        from(g in Grant,
          where:
            g.tenant_id == ^checkout.tenant_id and
              g.reference in ^[reference, "fit:" <> reference]
        ),
        set: [starts_at: begins, expires_at: ends]
      )
    end

    customer = Repo.get!(Customer, checkout.tenant_id)
    sub = Repo.get!(Clay.Billing.Subscription, invoice.subscription_id)

    if customer.current_subscription_id == invoice.subscription_id and
         sub.status in ["active", "trialing", "past_due"] do
      {begins, ends} = current_period(periods)
      {:ok, _} = Usage.configure_account(checkout.tenant_id, :pro, begins, ends)
    end
  end

  def periods(1, start, finish, _anchor) do
    if DateTime.compare(finish, start) != :gt, do: Repo.rollback(:invalid_invoice_period)
    [{start, finish}]
  end

  def periods(months, start, finish, anchor) do
    offset = (start.year - anchor.year) * 12 + start.month - anchor.month
    expected_end = DateTime.shift(start, month: months)

    if DateTime.compare(finish, DateTime.truncate(expected_end, :second)) == :lt,
      do: Repo.rollback(:invalid_invoice_period)

    boundaries =
      [start] ++
        Enum.map(1..(months - 1), &DateTime.shift(anchor, month: offset + &1)) ++ [finish]

    periods = Enum.zip(boundaries, tl(boundaries))

    if Enum.any?(periods, fn {begins, ends} -> DateTime.compare(ends, begins) != :gt end),
      do: Repo.rollback(:invalid_invoice_period)

    periods
  end

  def downgrade(tenant, subscription_id, start, finish) do
    customer = Repo.get!(Customer, tenant)

    if customer.current_subscription_id == subscription_id and Repo.get(Account, tenant) do
      {:ok, _} = Usage.configure_account(tenant, :free, start, finish)
    end
  end

  defp activate(tenant, subscription_id, periods) do
    customer = Repo.get!(Customer, tenant)

    if customer.current_subscription_id && customer.current_subscription_id != subscription_id do
      previous = Repo.get!(Clay.Billing.Subscription, customer.current_subscription_id)

      if previous.status in ["active", "trialing", "past_due"],
        do: Repo.rollback(:subscription_exists)
    end

    customer |> Ecto.Changeset.change(current_subscription_id: subscription_id) |> Repo.update!()
    {begins, ends} = current_period(periods)
    configure(tenant, :pro, begins, ends)
  end

  defp current_period(periods) do
    now = DateTime.utc_now()

    Enum.find(periods, hd(periods), fn {begins, ends} ->
      DateTime.compare(begins, now) != :gt and DateTime.compare(ends, now) == :gt
    end)
  end

  defp configure(tenant, plan, start, finish) do
    current = Repo.get(Account, tenant)

    cond do
      current && current.plan in [:pro, :credits] && plan == :credits ->
        :ok

      current && current.plan == :pro && plan == :pro &&
        DateTime.compare(start, DateTime.utc_now()) == :gt &&
          DateTime.compare(current.period_end, DateTime.utc_now()) == :gt ->
        :ok

      current && current.plan == plan && DateTime.compare(current.period_end, finish) == :gt ->
        :ok

      true ->
        case Usage.configure_account(tenant, plan, start, finish) do
          {:ok, _} -> :ok
          {:error, reason} -> Repo.rollback(reason)
        end
    end
  end

  defp insert(tenant, kind, reference, credits, start, finish) do
    Repo.one!(from a in Account, where: a.tenant_id == ^tenant, lock: "FOR UPDATE")

    attrs = %{
      tenant_id: tenant,
      kind: kind,
      reference: reference,
      credits: credits,
      remaining: credits,
      starts_at: start,
      expires_at: finish
    }

    case Repo.get_by(Grant, tenant_id: tenant, reference: reference) do
      nil ->
        grant = attrs |> Grant.changeset() |> Repo.insert!()

        Repo.insert_all("ledger_entries", [
          %{
            tenant_id: Ecto.UUID.dump!(tenant),
            grant_id: grant.id,
            kind: "grant",
            credits: grant.credits
          }
        ])

      grant ->
        if grant.kind != kind or not Decimal.equal?(grant.credits, credits) or
             DateTime.compare(grant.starts_at, start) != :eq or
             DateTime.compare(grant.expires_at, finish) != :eq,
           do: Repo.rollback(:idempotency_conflict)
    end
  end
end
