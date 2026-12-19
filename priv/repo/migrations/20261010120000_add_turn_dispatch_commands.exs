defmodule Clay.Repo.Migrations.AddTurnDispatchCommands do
  use Ecto.Migration

  # restore and stage drive a hosted turn on the worker (Clay.Runner.Driver).
  @kinds ~w(turn checkpoint stop)

  def up, do: kinds(@kinds ++ ~w(restore stage))

  def down do
    execute "DELETE FROM worker_commands WHERE kind IN ('restore', 'stage')"
    kinds(@kinds)
  end

  defp kinds(kinds) do
    drop constraint(:worker_commands, :worker_commands_kind)

    create constraint(:worker_commands, :worker_commands_kind,
             check: "kind IN (#{Enum.map_join(kinds, ", ", &"'#{&1}'")})"
           )
  end
end
