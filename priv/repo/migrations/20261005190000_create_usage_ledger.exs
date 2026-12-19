defmodule Clay.Repo.Migrations.CreateUsageLedger do
  use Ecto.Migration

  @sql Path.expand("../usage_ledger.sql", __DIR__)
  @external_resource @sql

  def up do
    @sql |> File.read!() |> String.split("-- next\n", trim: true) |> Enum.each(&execute/1)
  end

  def down do
    execute "DROP FUNCTION public.reserve(uuid, uuid, uuid, numeric, bigint, boolean)"
    execute "DROP FUNCTION public.settle(uuid, uuid, numeric, bigint, text)"
    execute "DROP FUNCTION public.release(uuid, uuid)"
    execute "DROP FUNCTION public.usage_resource(uuid, text, text, bigint)"

    execute "DROP FUNCTION public.usage_grant(uuid, text, numeric, text, timestamptz, timestamptz)"

    execute "DROP TABLE public.usage_breaker_days, public.ledger_entries, public.usage_allocations, public.usage_reservations, public.usage_sessions, public.usage_resources, public.usage_grants, public.usage_accounts"
  end
end
