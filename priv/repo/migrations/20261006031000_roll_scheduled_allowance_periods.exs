defmodule Clay.Repo.Migrations.RollScheduledAllowancePeriods do
  use Ecto.Migration

  @sql Path.expand("../usage_ledger.sql", __DIR__)
  @external_resource @sql

  def up do
    execute String.replace(
              original(),
              "  IF a.plan = 'free' OR v_now < a.period_start",
              """
                IF a.plan = 'pro' AND v_now >= a.period_end THEN
                  SELECT * INTO g FROM public.usage_grants
                    WHERE tenant_id = p_tenant AND kind = 'allowance' AND reference LIKE 'invoice:%'
                      AND starts_at <= v_now AND expires_at > v_now
                    ORDER BY starts_at DESC LIMIT 1;
                  IF FOUND THEN
                    a.period_start := g.starts_at;
                    a.period_end := g.expires_at;
                    UPDATE public.usage_accounts SET period_start = a.period_start, period_end = a.period_end
                      WHERE tenant_id = p_tenant;
                  END IF;
                END IF;
                IF a.plan = 'free' OR v_now < a.period_start
              """
              |> String.trim_trailing()
            )
  end

  def down, do: execute(original())

  defp original do
    @sql
    |> File.read!()
    |> String.split("-- next\n", trim: true)
    |> Enum.find(&String.starts_with?(&1, "CREATE FUNCTION public.reserve("))
    |> String.replace_prefix("CREATE FUNCTION", "CREATE OR REPLACE FUNCTION")
  end
end
