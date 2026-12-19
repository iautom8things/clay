defmodule Clay.Repo.Migrations.AddFitClaimLedgerKind do
  use Ecto.Migration

  # A settled fit claim moves credit from fit grants to the grants a turn drew on.
  def up do
    execute "ALTER TABLE public.ledger_entries DROP CONSTRAINT ledger_entries_kind_check"

    execute """
    ALTER TABLE public.ledger_entries ADD CONSTRAINT ledger_entries_kind_check
      CHECK (kind IN ('grant', 'reserve', 'settle', 'release', 'fit_claim'))
    """
  end

  def down do
    execute "ALTER TABLE public.ledger_entries DROP CONSTRAINT ledger_entries_kind_check"

    execute """
    ALTER TABLE public.ledger_entries ADD CONSTRAINT ledger_entries_kind_check
      CHECK (kind IN ('grant', 'reserve', 'settle', 'release'))
    """
  end
end
