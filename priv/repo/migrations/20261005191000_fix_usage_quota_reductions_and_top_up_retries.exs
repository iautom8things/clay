defmodule Clay.Repo.Migrations.FixUsageQuotaReductionsAndTopUpRetries do
  use Ecto.Migration

  @original_sql Path.expand("../usage_ledger.sql", __DIR__)
  @fixed_sql Path.expand("../usage_ledger_review_fixes.sql", __DIR__)
  @external_resource @original_sql
  @external_resource @fixed_sql

  def up do
    @fixed_sql |> File.read!() |> String.split("-- next\n", trim: true) |> Enum.each(&execute/1)
  end

  def down do
    @original_sql
    |> File.read!()
    |> String.split("-- next\n", trim: true)
    |> Enum.filter(
      &String.starts_with?(&1, [
        "CREATE FUNCTION public.usage_grant(",
        "CREATE FUNCTION public.usage_resource("
      ])
    )
    |> Enum.each(
      &execute(String.replace_prefix(&1, "CREATE FUNCTION", "CREATE OR REPLACE FUNCTION"))
    )
  end
end
