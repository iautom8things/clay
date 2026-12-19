defmodule Clay.ProjectIdentityTest do
  # shared: application config workspace is global
  use Clay.DataCase, async: false
  @moduletag area: :storage
  alias Clay.{Agent, Chat, Jobs, Projects}
  alias Clay.Accounts.Scope

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    previous = Application.fetch_env!(:clay, :workspace)
    Application.put_env(:clay, :workspace, tmp)
    on_exit(fn -> Application.put_env(:clay, :workspace, previous) end)
    a = Scope.for_user(Clay.AccountsFixtures.user_fixture())
    b = Scope.for_user(Clay.AccountsFixtures.user_fixture())
    {:ok, one} = Projects.create(a, "Same label")
    {:ok, two} = Projects.create(b, "Same label")
    %{one: one, two: two}
  end

  test "agent registrations and broadcasts distinguish the same slug in two tenants", %{
    one: one,
    two: two
  } do
    first = start_supervised!(Supervisor.child_spec({Agent, one.id}, id: one.id))
    second = start_supervised!(Supervisor.child_spec({Agent, two.id}, id: two.id))
    assert [{^first, _}] = Registry.lookup(Clay.AgentRegistry, one.id)
    assert [{^second, _}] = Registry.lookup(Clay.AgentRegistry, two.id)
    assert Registry.lookup(Clay.AgentRegistry, one.slug) == []
    assert Agent.status(one.id) == :idle
    assert Agent.status(two.id) == :idle
    Chat.subscribe(one.id)
    Chat.append(two, :status, text: "other tenant")
    Chat.append(one, :status, text: "own tenant")
    assert_receive {:chat, %{"text" => "own tenant"}}
    refute_receive {:chat, %{"text" => "other tenant"}}
  end

  test "job lists and dismissal stay within their project UUID", %{one: one, two: two} do
    Chat.subscribe(one.id)
    id = Jobs.start(one.id, "identity test", fn _ -> {:ok, "finished"} end)
    assert %{success: 1} = Oban.drain_queue(queue: :pipeline)
    assert_receive {:job, %{id: ^id, status: :done}}
    assert Enum.any?(Jobs.list(one.id), &(&1.id == id))
    refute Enum.any?(Jobs.list(two.id), &(&1.id == id))
    Jobs.dismiss(two.id, id)
    assert Enum.any?(Jobs.list(one.id), &(&1.id == id))
    Jobs.dismiss(one.id, id)
    refute Enum.any?(Jobs.list(one.id), &(&1.id == id))
  end

  test "moving an owner's folder refuses when all 99 candidate names are occupied", %{
    tmp_dir: tmp
  } do
    owner = Scope.for_user(Clay.Accounts.local_owner!())
    {:ok, project} = Projects.create(owner, "Original")

    for name <- ["new_title" | for(n <- 2..99, do: "new_title_#{n}")],
        do: File.mkdir_p!(Path.join(tmp, name))

    assert {:error, :no_free_name} = Projects.move_to_title(%{project | title: "New title"})
    assert File.dir?(project.dir)
    assert Projects.get!(project.id).dir == project.dir
  end
end
