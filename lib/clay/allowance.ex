defmodule Clay.Allowance do
  @moduledoc "Read models and access checks for the catalog-priced allowance UI."
  import Ecto.Query
  alias Clay.{Authz, Projects, Repo}
  alias Clay.Billing.Catalog
  alias Clay.Usage.{Account, Grant}

  def snapshot(scope) do
    case Authz.authorize(scope, :read, {:tenant, scope && scope.tenant_id}) do
      :ok ->
        for_tenant(scope.tenant_id)

      _ ->
        %{
          managed?: Clay.Hosted.enabled?(),
          read_only?: true,
          balance: Decimal.new(0),
          capacity: Decimal.new(0),
          fit: Decimal.new(0),
          fraction: 0.0,
          low?: true,
          out?: true,
          plan: :free,
          spent: Decimal.new(0),
          period_end: nil
        }
    end
  end

  def for_tenant(tenant_id) do
    now = DateTime.utc_now()
    account = Repo.get(Account, tenant_id)

    grants =
      Repo.all(
        from g in Grant,
          where: g.tenant_id == ^tenant_id and g.starts_at <= ^now and g.expires_at > ^now
      )

    ordinary = Enum.reject(grants, &(&1.kind in ~w(fit pack_fit)))
    fit = Enum.filter(grants, &(&1.kind in ~w(fit pack_fit)))
    balance = total(ordinary, :remaining)
    capacity = total(ordinary, :credits)
    managed? = account != nil or Clay.Hosted.enabled?()

    period_active? =
      account != nil and DateTime.compare(account.period_start, now) != :gt and
        DateTime.compare(account.period_end, now) == :gt

    paid_month? =
      account != nil and account.plan == :pro and Enum.any?(ordinary, &(&1.kind == "allowance"))

    pack_account? =
      account != nil and account.plan == :credits and
        DateTime.compare(account.period_start, now) != :gt

    writable? =
      not managed? or
        (account != nil and account.plan != :free and
           (period_active? or paid_month? or pack_account?))

    %{
      managed?: managed?,
      read_only?: not writable?,
      balance: balance,
      capacity: capacity,
      fit: total(fit, :remaining),
      fraction: fraction(balance, capacity),
      low?: Decimal.compare(balance, Decimal.new(Catalog.units()["low_balance"])) != :gt,
      out?: Decimal.compare(balance, 0) != :gt,
      plan: if(account, do: account.plan, else: :free),
      spent: spent(tenant_id),
      period_end: account && account.period_end
    }
  end

  def estimate(project) do
    cost =
      project.agent_usage
      |> Enum.reverse()
      |> Enum.find_value(fn entry ->
        case entry["estimated_cost_usd"] do
          n when is_number(n) and n >= 0 -> Decimal.from_float(n * 1.0)
          _ -> nil
        end
      end)

    Decimal.div(
      cost || Decimal.new(Catalog.units()["fresh_estimate_usd"]),
      Decimal.new(Catalog.units()["cost_usd"])
    )
    |> Decimal.round(1, :ceiling)
  end

  def confirmation?(estimate),
    do: Decimal.compare(estimate, Decimal.new(Catalog.units()["estimate_threshold"])) == :gt

  def access(project) do
    state = for_tenant(project.tenant_id)

    cond do
      state.read_only? ->
        {:error, :read_only}

      state.managed? and state.out? ->
        {:error, :insufficient_credits}

      project.allowance_pause ->
        {:error, :allowance_paused}

      true ->
        :ok
    end
  end

  def resume(project) do
    fresh = Projects.get!(project.id)

    with :ok <- access(%{fresh | allowance_pause: nil}) do
      {:ok, Projects.update(fresh, allowance_pause: nil)}
    end
  end

  defp spent(tenant_id) do
    %{rows: [[amount]]} =
      Repo.query!(
        "SELECT COALESCE(sum(actual_credits), 0) FROM public.usage_reservations WHERE tenant_id = $1 AND state = 'settled'",
        [Ecto.UUID.dump!(tenant_id)]
      )

    Catalog.cost(amount)
  end

  defp total(grants, field),
    do: Enum.reduce(grants, Decimal.new(0), &Decimal.add(&2, Map.fetch!(&1, field)))

  defp fraction(_, %Decimal{coef: 0}), do: 0.0

  defp fraction(balance, capacity),
    do: balance |> Decimal.div(capacity) |> Decimal.to_float() |> min(1.0) |> max(0.0)
end
