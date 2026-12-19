defmodule Clay.Repo.Migrations.ClearSealedCredentials do
  use Ecto.Migration

  # Every path that ends a session (set_state, kill-switch containment, screening
  # quarantine) drops its sealed key, whichever role writes the row.
  def up do
    execute """
    CREATE FUNCTION public.clear_sealed_credential() RETURNS trigger
    LANGUAGE plpgsql SET search_path = pg_catalog, public AS $$
    BEGIN
      NEW.sealed_credential := NULL;
      RETURN NEW;
    END $$;
    """

    execute "REVOKE ALL ON FUNCTION public.clear_sealed_credential() FROM PUBLIC"

    execute """
    CREATE TRIGGER sessions_clear_sealed_credential
    BEFORE INSERT OR UPDATE ON public.sessions
    FOR EACH ROW WHEN (NEW.state <> 'active' AND NEW.sealed_credential IS NOT NULL)
    EXECUTE FUNCTION public.clear_sealed_credential();
    """

    execute "UPDATE public.sessions SET sealed_credential = NULL WHERE state <> 'active'"
  end

  def down do
    execute "DROP TRIGGER sessions_clear_sealed_credential ON public.sessions"
    execute "DROP FUNCTION public.clear_sealed_credential()"
  end
end
