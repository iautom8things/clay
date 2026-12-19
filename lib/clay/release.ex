defmodule Clay.Release do
  @moduledoc "Database migration entry point for the control release."

  def migrate do
    Application.load(:clay)

    if Clay.Hosted.role() != :control do
      raise "Only the control role can migrate the database"
    end

    {:ok, _, _} =
      Ecto.Migrator.with_repo(Clay.Repo, &Ecto.Migrator.run(&1, :up, all: true))

    :ok
  end

  @doc "Installs the gateway role after migration, using the control database owner. Supply its password separately."
  def install_gateway_role do
    Application.load(:clay)

    if Clay.Hosted.role() != :control,
      do: raise("Only the control role can install gateway grants")

    role = Clay.Gateway.Repo.role()

    unless role =~ ~r/\A[a-z_][a-z0-9_]{0,62}\z/,
      do: raise("Gateway role #{inspect(role)} is not a plain Postgres identifier")

    {:ok, _, _} =
      Ecto.Migrator.with_repo(Clay.Repo, fn repo ->
        {:ok, :ok} =
          repo.transaction(fn ->
            :clay
            |> Application.app_dir("priv/repo/gateway_role.sql")
            |> File.read!()
            |> String.replace("clay_gateway", role)
            |> String.split("-- next", trim: true)
            |> Enum.each(&repo.query!(&1))
          end)
      end)

    :ok
  end
end
