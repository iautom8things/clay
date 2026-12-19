defmodule Clay.DataCase do
  @moduledoc "Test case for database tests with a transaction per test."

  use ExUnit.CaseTemplate

  using do
    quote do
      @before_compile Clay.TestTiers
      alias Clay.Repo
      import Ecto
      import Ecto.Changeset
      import Ecto.Query
      import Clay.DataCase, only: [errors_on: 1]
    end
  end

  setup tags do
    Clay.DataCase.setup_sandbox(tags)
    :ok
  end

  def errors_on(changeset),
    do: Ecto.Changeset.traverse_errors(changeset, &ClayWeb.CoreComponents.translate_error/1)

  def setup_sandbox(tags) do
    opts = Map.to_list(Map.take(tags, [:ownership_timeout]))
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Clay.Repo, [shared: not tags[:async]] ++ opts)
    children = if tags[:async], do: nil, else: Clay.TestTasks.snapshot()

    on_exit(fn ->
      try do
        if children, do: Clay.TestTasks.cleanup(children)
      after
        Ecto.Adapters.SQL.Sandbox.stop_owner(owner)
      end
    end)
  end
end
