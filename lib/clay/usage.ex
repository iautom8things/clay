defmodule Clay.Usage do
  @moduledoc """
  Credit ledger and admission quotas. These APIs accept trusted control-plane or
  verified gateway data, never browser parameters. Tenant binding is checked by
  the caller before admission. PostgreSQL owns every balance mutation.

  Credits measure cost at $0.04 each. Decimal values preserve fractional credits.
  Session IDs are allocated before launching a sandbox and never reused after close.
  """
  import Ecto.Query
  alias Clay.Repo
  alias Clay.Usage.Account

  @errors ~w(account_not_found idempotency_conflict invalid_grant invalid_top_up grant_cap
    invalid_reservation read_only session_ceiling inactive_session concurrency_cap sandbox_cap
    insufficient_credits breaker_open reservation_not_found reservation_finished invalid_settlement
    provider_request_conflict invalid_resource project_cap storage_cap)a
  @error_names Map.new(@errors, &{Atom.to_string(&1), &1})

  @doc "Sets limits for a verified billing period without changing existing grants or holds."
  def configure_account(tenant_id, plan, period_start, period_end)
      when plan in [:free, :trial, :credits, :pro] do
    Repo.transaction(fn ->
      account = Repo.one(from a in Account, where: a.tenant_id == ^tenant_id, lock: "FOR UPDATE")

      attrs =
        Map.merge(limits(plan), %{
          tenant_id: tenant_id,
          plan: plan,
          period_start: period_start,
          period_end: period_end
        })

      case (account || %Account{}) |> Account.changeset(attrs) |> Repo.insert_or_update() do
        {:ok, account} -> account
        {:error, changeset} -> Repo.rollback(changeset)
      end
    end)
  end

  def limits(plan) when plan in [:free, :trial, :credits, :pro] do
    %{
      sandbox_limit_seconds: if(plan == :free, do: 0, else: to_timeout(hour: 15) |> div(1000)),
      storage_limit_bytes: if(plan == :pro, do: 25_000_000_000, else: 1_000_000_000),
      project_limit: Map.fetch!(Application.fetch_env!(:clay, :project_limits), plan),
      concurrency_limit:
        case plan do
          :free -> 0
          :pro -> 2
          _ -> 1
        end
    }
  end

  @doc "Converts measured USD cost into credits, rounded up to a billionth of a credit."
  def credits_for_cost(cost) do
    cost |> Decimal.new() |> Decimal.div(Decimal.new("0.04")) |> Decimal.round(9, :ceiling)
  end

  @doc "Grants capped monthly allowance, fit credit, or the once-only trial allowance."
  def grant(tenant_id, kind, credits, reference, starts_at, expires_at)
      when kind in [:allowance, :fit, :trial] do
    call(
      "usage_grant",
      [uuid(tenant_id), Atom.to_string(kind), decimal(credits), reference, starts_at, expires_at],
      "uuid, text, numeric, text, timestamptz, timestamptz"
    )
  end

  @doc """
  Adds a pack and its separate 10% fit allowance, valid for 12 calendar months.
  Supply the billing event's purchase time when known. When omitted, PostgreSQL
  uses the original grant's time on retries and the current time on first purchase.
  References allow 196 characters and cannot start with the reserved `fit:` prefix.
  """
  def top_up(tenant_id, pack, reference, purchased_at \\ nil)
      when pack in [:starter, :workshop] do
    credits = if pack == :starter, do: 100, else: 275

    call(
      "usage_grant",
      [
        uuid(tenant_id),
        "top_up",
        Decimal.new(credits),
        reference,
        purchased_at,
        if(purchased_at, do: DateTime.shift(purchased_at, month: 12))
      ],
      "uuid, text, numeric, text, timestamptz, timestamptz"
    )
  end

  @doc "Atomically reserves worst-case credits and sandbox seconds before work starts."
  def reserve(tenant_id, session_id, reservation_id, credits, opts \\ []) do
    call(
      "reserve",
      [
        uuid(tenant_id),
        uuid(session_id),
        uuid(reservation_id),
        decimal(credits),
        Keyword.get(opts, :sandbox_seconds, 0),
        Keyword.get(opts, :fit, false)
      ],
      "uuid, uuid, uuid, numeric, bigint, boolean"
    )
  end

  @doc "Settles measured cost once. Actual cost and seconds must fit the reservation."
  def settle(tenant_id, reservation_id, credits, opts \\ []) do
    call(
      "settle",
      [
        uuid(tenant_id),
        uuid(reservation_id),
        decimal(credits),
        Keyword.get(opts, :sandbox_seconds, 0),
        Keyword.get(opts, :provider_request_id)
      ],
      "uuid, uuid, numeric, bigint, text"
    )
  end

  @doc "Releases a known unused reservation. Unknown upstream outcomes must stay held."
  def release(tenant_id, reservation_id),
    do: call("release", [uuid(tenant_id), uuid(reservation_id)], "uuid, uuid")

  @doc "Closes admission for a session once every request has settled or released."
  def close_session(tenant_id, session_id) do
    Repo.transaction(fn ->
      Repo.one!(from a in Account, where: a.tenant_id == ^tenant_id, lock: "FOR UPDATE")

      %{rows: [[held]]} =
        Repo.query!(
          "SELECT count(*) FROM public.usage_reservations WHERE tenant_id = $1 AND session_id = $2 AND state = 'reserved'",
          [uuid(tenant_id), uuid(session_id)]
        )

      if held > 0, do: Repo.rollback(:reservations_pending)

      %{num_rows: count} =
        Repo.query!(
          "UPDATE public.usage_sessions SET active = false WHERE tenant_id = $1 AND id = $2",
          [uuid(tenant_id), uuid(session_id)]
        )

      if count == 0, do: Repo.rollback(:session_not_found)
      :closed
    end)
  end

  @doc "Records absolute project or object-version usage atomically against aggregate caps."
  def put_resource(tenant_id, kind, key, amount)
      when kind in [:project, :current_bytes, :retained_bytes],
      do:
        call(
          "usage_resource",
          [uuid(tenant_id), Atom.to_string(kind), key, amount],
          "uuid, text, text, bigint"
        )

  @doc "Claims new immutable storage once, before writing bytes. Existing claims never permit another write."
  def claim_storage(tenant_id, key, amount) do
    Repo.transaction(fn ->
      now = DateTime.utc_now()

      %Account{}
      |> Account.changeset(
        Map.merge(limits(:free), %{
          tenant_id: tenant_id,
          plan: :free,
          period_start: now,
          period_end: DateTime.shift(now, month: 1)
        })
      )
      |> Repo.insert!(on_conflict: :nothing)

      Repo.one!(from a in Account, where: a.tenant_id == ^tenant_id, lock: "FOR UPDATE")

      %{rows: rows} =
        Repo.query!(
          "SELECT amount FROM public.usage_resources WHERE tenant_id = $1 AND kind = 'current_bytes' AND key = $2",
          [uuid(tenant_id), key]
        )

      case rows do
        [] ->
          case put_resource(tenant_id, :current_bytes, key, amount) do
            {:ok, _} -> :new
            {:error, reason} -> Repo.rollback(reason)
          end

        [[^amount]] ->
          :existing

        _ ->
          Repo.rollback(:idempotency_conflict)
      end
    end)
  end

  @doc "Returns currently spendable credits, excluding holds, expired grants, and future grants."
  def balance(tenant_id, opts \\ []) do
    %{rows: [[balance]]} =
      Repo.query!(
        """
        SELECT COALESCE(sum(remaining), 0) FROM public.usage_grants
        WHERE tenant_id = $1 AND starts_at <= clock_timestamp() AND expires_at > clock_timestamp()
          AND ((kind IN ('fit', 'pack_fit')) = $2)
        """,
        [uuid(tenant_id), Keyword.get(opts, :fit, false)]
      )

    balance
  end

  @doc "Reads the account's append-only audit trail in insertion order."
  def entries(tenant_id) do
    result =
      Repo.query!(
        "SELECT kind, credits, sandbox_seconds, provider_request_id, reservation_id FROM public.ledger_entries WHERE tenant_id = $1 ORDER BY id",
        [uuid(tenant_id)]
      )

    Enum.map(result.rows, &Map.new(Enum.zip(result.columns, &1)))
  end

  @doc "Measured session usage from paired ledger reservations and settlements, excluding holds."
  def session_usage(tenant_id, session_id) do
    %{rows: [[credits, seconds]]} =
      Repo.query!(
        """
        SELECT COALESCE(sum(-held.credits - settled.credits), 0),
               COALESCE(sum(settled.sandbox_seconds), 0)::bigint
        FROM public.ledger_entries settled
        JOIN public.ledger_entries held
          ON held.reservation_id = settled.reservation_id AND held.kind = 'reserve'
          AND held.tenant_id = settled.tenant_id AND held.session_id = settled.session_id
        WHERE settled.tenant_id = $1 AND settled.session_id = $2 AND settled.kind = 'settle'
        """,
        [uuid(tenant_id), uuid(session_id)]
      )

    %{credits: credits, sandbox_seconds: seconds}
  end

  defp call(function, params, types) do
    args =
      types
      |> String.split(", ")
      |> Enum.with_index(1)
      |> Enum.map_join(", ", fn {type, i} -> "$#{i}::#{type}" end)

    case Repo.query("SELECT public.#{function}(#{args})", params) do
      {:ok, %{rows: [[%{"error" => error}]]}} -> {:error, Map.fetch!(@error_names, error)}
      {:ok, %{rows: [[result]]}} -> {:ok, result}
      {:error, error} -> {:error, error}
    end
  end

  defp uuid(id), do: Ecto.UUID.dump!(id)
  defp decimal(%Decimal{} = value), do: value
  defp decimal(value) when is_integer(value) or is_binary(value), do: Decimal.new(value)
end
