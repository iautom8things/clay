defmodule Clay.PluginFixtures do
  @moduledoc false
  import ExUnit.Assertions

  @doc """
  Runs a plugin as the app does: `Clay.Plugins.run/2` inserts its job and
  waits, and this process executes the job after the insert commits, as an
  Oban queue would. Inline Oban would run the whole plugin inside the
  insert's transaction, which Ecto closes after 15 s.
  """
  def run_plugin(project, args) do
    caller = self()

    executor =
      ExUnit.Callbacks.start_supervised!(
        Supervisor.child_spec(
          {Task,
           fn ->
             receive do
               :run -> :ok
             end

             Clay.Chat.subscribe(Clay.Project.key(project))
             run = Task.async(Clay.Plugins, :run, [project, args])
             ref = run.ref

             result =
               receive do
                 {:job, %{kind: "plugin", status: :running}} ->
                   Oban.drain_queue(queue: :pipeline)
                   Task.await(run, :infinity)

                 {^ref, result} ->
                   Process.demonitor(ref, [:flush])
                   result
               end

             send(caller, {:plugin_result, self(), result})
           end},
          id: make_ref()
        )
      )

    Ecto.Adapters.SQL.Sandbox.allow(Clay.Repo, caller, executor)
    monitor = Process.monitor(executor)
    send(executor, :run)

    receive do
      {:plugin_result, ^executor, result} ->
        assert_receive {:DOWN, ^monitor, :process, ^executor, :normal}, to_timeout(second: 15)
        result

      {:DOWN, ^monitor, :process, ^executor, reason} ->
        flunk("the plugin run crashed: #{inspect(reason)}")
    after
      to_timeout(minute: 5) -> flunk("the plugin run took longer than 5 minutes")
    end
  end
end
