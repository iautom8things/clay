defmodule Clay.Repo.Migrations.AllowUndispatchedSandboxCancellation do
  use Ecto.Migration

  def up do
    drop constraint(:sandbox_attempts, :sandbox_attempts_state)

    create constraint(:sandbox_attempts, :sandbox_attempts_state,
             check: """
             state IN ('admitted', 'launch_unknown', 'running', 'stopping', 'stopped', 'cancelled')
             AND ((state IN ('stopped', 'cancelled')) = (terminal_at IS NOT NULL))
             AND (state <> 'cancelled' OR (launched_at IS NULL AND cardinality(task_ids) = 0))
             """
           )
  end

  def down do
    drop constraint(:sandbox_attempts, :sandbox_attempts_state)

    create constraint(:sandbox_attempts, :sandbox_attempts_state,
             check:
               "state IN ('admitted', 'launch_unknown', 'running', 'stopping', 'stopped') AND ((state = 'stopped') = (terminal_at IS NOT NULL))"
           )
  end
end
