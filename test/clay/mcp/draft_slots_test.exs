defmodule Clay.MCP.DraftSlotsTest do
  # shared: draft renders compete for the VM-wide render slots.
  use Clay.TestCase, async: false
  @moduletag area: :mcp
  alias Clay.MCP.DraftCalls

  defp held(parent, label) do
    Task.async(fn ->
      DraftCalls.running(
        "look",
        %{"id" => label, :project => %Clay.Project{slug: "slots", dir: System.tmp_dir!()}},
        fn ->
          send(parent, {:inside, label, self()})

          receive do
            :release -> label
          end
        end
      )
    end)
  end

  @tag spec: "clay.drafting_areas.render_slots"
  test "ordinary calls scale to owner-mode slots and hosted stays capped at three" do
    previous = Application.fetch_env(:clay, :hosted)
    on_exit(fn -> Clay.FakeAgentCLI.restore_env([{:hosted, previous}]) end)

    Application.put_env(:clay, :hosted, false)
    assert Clay.Proposals.Queue.render_slots() == max(System.schedulers_online() - 2, 4)

    Application.put_env(:clay, :hosted, true)
    assert Clay.Proposals.Queue.render_slots() == 3

    parent = self()
    tasks = for label <- ~w(a b c d), do: held(parent, label)
    assert_receive {:inside, first, first_pid}, 2000
    assert_receive {:inside, second, second_pid}, 2000
    assert_receive {:inside, extra, extra_pid}, 2000
    refute_received {:inside, _, _}
    send(first_pid, :release)
    assert_receive {:inside, third, third_pid}, 2000
    assert Enum.sort([first, second, third, extra]) == ~w(a b c d)
    send(extra_pid, :release)
    send(second_pid, :release)
    send(third_pid, :release)
    assert Enum.sort(Task.await_many(tasks, 5000)) == ~w(a b c d)
  end

  @tag spec: "clay.drafting_areas.render_slots"
  test "scene and main calls reach their function with all slots held" do
    tasks = for label <- ~w(a b c), do: held(self(), label)
    assert_receive {:inside, _, first}, 2000
    assert_receive {:inside, _, second}, 2000
    assert_receive {:inside, _, third}, 2000

    assert DraftCalls.running(
             "scene",
             %{"id" => "c", :project => %Clay.Project{slug: "slots", dir: System.tmp_dir!()}},
             fn -> :scene end
           ) == :scene

    assert DraftCalls.running("look", nil, fn -> :main end) == :main
    send(first, :release)
    send(second, :release)
    send(third, :release)
    Task.await_many(tasks, 5000)
  end

  @tag spec: "clay.drafting_areas.render_slots"
  test "a crashed caller frees its slot" do
    parent = self()

    {pid, ref} =
      spawn_monitor(fn ->
        DraftCalls.running(
          "look",
          %{"id" => "a", :project => %Clay.Project{slug: "slots", dir: System.tmp_dir!()}},
          fn ->
            send(parent, {:inside, "a", self()})

            receive do
              :release -> :ok
            end
          end
        )
      end)

    task = held(parent, "b")
    assert_receive {:inside, "a", ^pid}, 2000
    assert_receive {:inside, "b", second}, 2000
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 2000
    next = held(parent, "c")
    assert_receive {:inside, "c", third}, 2000
    send(second, :release)
    send(third, :release)
    Task.await_many([task, next], 5000)
  end

  @tag spec: ["agents.proposals_multicam.queue", "clay.drafting_areas.render_slots"]
  test "four contenders wait in real order while an ordinary draft keeps the reserved slot" do
    previous = Application.fetch_env(:clay, :hosted)
    on_exit(fn -> Clay.FakeAgentCLI.restore_env([{:hosted, previous}]) end)
    Application.put_env(:clay, :hosted, true)

    parent = self()
    Clay.Chat.subscribe("render-parent")

    launch = fn label, contender? ->
      project = %Clay.Project{
        id: label,
        slug: label,
        dir: System.tmp_dir!(),
        parent_id: if(contender?, do: "render-parent")
      }

      pid =
        start_supervised!(
          {Task,
           fn ->
             DraftCalls.running("look", %{"id" => label, :project => project}, fn ->
               send(parent, {:rendering, label, self()})

               receive do
                 :release -> :ok
               end
             end)
           end},
          id: label
        )

      pid
    end

    first = launch.("first", true)
    assert_receive {:rendering, "first", ^first}, 2000
    second = launch.("second", true)
    assert_receive {:rendering, "second", ^second}, 2000
    third = launch.("third", true)
    assert_receive {:round, {:progress, "third", :render, %{state: :waiting, position: 1}}}, 2000
    fourth = launch.("fourth", true)
    assert_receive {:round, {:progress, "fourth", :render, %{state: :waiting, position: 2}}}, 2000
    ordinary = launch.("ordinary", false)
    assert_receive {:rendering, "ordinary", ^ordinary}, 2000
    refute_received {:rendering, "third", _}
    refute_received {:rendering, "fourth", _}
    monitor = Process.monitor(first)
    Process.exit(first, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^first, :killed}, 2000
    assert_receive {:rendering, "third", ^third}, 2000
    refute_received {:rendering, "fourth", _}
    assert length(Clay.Proposals.Queue.render_state()) == 4
    send(second, :release)
    assert_receive {:rendering, "fourth", ^fourth}, 2000
    for pid <- [third, fourth, ordinary], do: send(pid, :release)
  end

  @tag spec: "agents.proposals_multicam.queue"
  test "an expired waiting timer cannot release a caller already admitted" do
    assert {:ok, token} = Clay.Proposals.Queue.render(nil, false)

    try do
      send(Clay.Proposals.Queue, {:render_timeout, token})
      assert [%{state: :running}] = Clay.Proposals.Queue.render_state()
    after
      Clay.Proposals.Queue.render_done(token)
    end
  end
end
