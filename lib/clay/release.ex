defmodule Clay.Release do
  @moduledoc "Database migration entry point for the release."

  def migrate do
    Application.load(:clay)

    {:ok, _, _} =
      Ecto.Migrator.with_repo(Clay.Repo, &Ecto.Migrator.run(&1, :up, all: true))

    :ok
  end
end
