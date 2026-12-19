defmodule Clay.Runner.ArtifactsTest do
  # shared: application config hosted, project_storage is global
  use Clay.DataCase, async: false
  @moduletag area: :runner

  alias Clay.{Runner, Storage, Usage}
  import Clay.RunnerFixtures
  import Clay.StorageFixtures

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    {actor, project} = project_fixture(Path.join(tmp, "project"))
    session = session_fixture(%{tenant_id: actor.tenant_id, project_id: project.id})
    backend = {Storage.Local, %{root: Path.join(tmp, "objects")}}
    previous = Application.fetch_env(:clay, :project_storage)
    Application.put_env(:clay, :project_storage, backend)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:clay, :project_storage, value)
        :error -> Application.delete_env(:clay, :project_storage)
      end
    end)

    key = "staging/#{session.id}/#{project.id}/#{Ecto.UUID.generate()}/#{Ecto.UUID.generate()}"
    data = "opaque artifact bytes"
    claim = %{"key" => key, "sha256" => Storage.sha256(data), "size" => byte_size(data)}

    %{
      actor: actor,
      project: project,
      session: session,
      backend: backend,
      claim: claim,
      data: data
    }
  end

  test "control replay exposes an artifact only after a matching HEAD", context do
    %{session: session, backend: backend, claim: claim, data: data} = context
    assert :ok = Storage.call(backend, :put, [claim["key"], data])
    assert {:ok, 1} = Runner.append(Repo, session.id, 1, "artifact", claim)

    assert {:ok, [%{"seq" => 1, "kind" => "artifact", "payload" => ^claim}]} =
             Runner.events(session.id)

    assert :ok = Storage.call(backend, :put, [claim["key"], "changed bytes"])

    assert {:ok, [%{"seq" => 1, "kind" => "artifact_rejected", "payload" => %{}}]} =
             Runner.events(session.id)
  end

  test "missing, mismatched and cross-session claims never become artifacts or mutate project state",
       context do
    %{session: session, backend: backend, claim: claim, data: data, project: project} = context
    before = Repo.get!(Clay.Projects.Record, project.id)
    assert :ok = Storage.call(backend, :put, [claim["key"], data])
    foreign = String.replace(claim["key"], session.id, Ecto.UUID.generate())
    foreign_project = String.replace(claim["key"], project.id, Ecto.UUID.generate())
    assert :ok = Storage.call(backend, :put, [foreign, data])
    assert :ok = Storage.call(backend, :put, [foreign_project, data])

    claims = [
      %{claim | "key" => Path.dirname(claim["key"]) <> "/" <> Ecto.UUID.generate()},
      %{claim | "key" => foreign},
      %{claim | "key" => foreign_project},
      %{claim | "size" => byte_size(data) + 1},
      %{claim | "sha256" => String.duplicate("b", 64)}
    ]

    for {forged, seq} <- Enum.with_index(claims, 1) do
      assert {:ok, ^seq} = Runner.append(Repo, session.id, seq, "artifact", forged)
    end

    assert {:ok, 6} = Runner.append(Repo, session.id, 6, "turn_completed", %{})
    assert {:ok, events} = Runner.events(session.id)

    assert Enum.map(events, & &1["kind"]) ==
             List.duplicate("artifact_rejected", 5) ++ ["turn_completed"]

    assert Enum.map(events, & &1["seq"]) == Enum.to_list(1..6)
    assert Repo.get!(Clay.Projects.Record, project.id) == before
    assert {:ok, []} = Runner.events(session.id, 6)
  end

  test "forged usage leaves balances and the ledger unchanged; measured usage comes only from settled rows",
       context do
    %{actor: actor, session: session} = context
    now = DateTime.utc_now()

    assert {:ok, _} =
             Usage.configure_account(
               actor.tenant_id,
               :credits,
               DateTime.add(now, -60),
               DateTime.shift(now, month: 1)
             )

    assert {:ok, _} = Usage.top_up(actor.tenant_id, :starter, "pack")

    assert {:ok, _} =
             Usage.reserve(actor.tenant_id, session.id, session.reservation_id, 10,
               sandbox_seconds: 100
             )

    before = Usage.entries(actor.tenant_id)
    balance = Usage.balance(actor.tenant_id)

    assert {:error, :invalid_event} =
             Runner.append(Repo, session.id, 1, "usage", %{"credits" => -1000})

    for kind <- ~w(progress chat turn_completed artifact) do
      assert {:error, :invalid_payload} =
               Runner.append(Repo, session.id, 1, kind, %{
                 "text" => "paid",
                 "usage" => %{"credits" => 0}
               })
    end

    assert Usage.entries(actor.tenant_id) == before
    assert Decimal.equal?(Usage.balance(actor.tenant_id), balance)
    assert {:ok, []} = Runner.events(session.id)
    assert %{credits: zero, sandbox_seconds: 0} = Usage.session_usage(actor.tenant_id, session.id)
    assert Decimal.equal?(zero, 0)

    assert {:ok, _} =
             Usage.settle(actor.tenant_id, session.reservation_id, "2.5", sandbox_seconds: 30)

    assert %{credits: measured, sandbox_seconds: 30} =
             Usage.session_usage(actor.tenant_id, session.id)

    assert Decimal.equal?(measured, "2.5")

    assert %{credits: zero, sandbox_seconds: 0} =
             Usage.session_usage(Ecto.UUID.generate(), session.id)

    assert Decimal.equal?(zero, 0)
  end

  test "hosted CLI usage claims are never recorded as usage", %{project: project} do
    previous = Application.fetch_env(:clay, :hosted)
    Application.put_env(:clay, :hosted, true)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:clay, :hosted, value)
        :error -> Application.delete_env(:clay, :hosted)
      end
    end)

    before = Repo.get!(Clay.Projects.Record, project.id)
    assert is_nil(Clay.Agent.Usage.record(project.id, "codex", Clay.Agent.Usage.new()))
    assert Repo.get!(Clay.Projects.Record, project.id) == before
  end

  test "replay pages bound bytes and preserve every cursor for a large-text flood", %{
    session: session
  } do
    payload = %{"text" => String.duplicate("x", 65_525)}

    for seq <- 1..20,
        do: assert({:ok, ^seq} = Runner.append(Repo, session.id, seq, "chat", payload))

    sequences =
      Stream.unfold(0, fn cursor ->
        case Runner.events(session.id, cursor) do
          {:ok, []} ->
            nil

          {:ok, page} ->
            assert length(page) <= 4
            assert Enum.sum(Enum.map(page, &byte_size(Jason.encode!(&1["payload"])))) <= 262_144
            {Enum.map(page, & &1["seq"]), List.last(page)["seq"]}
        end
      end)
      |> Enum.concat()

    assert sequences == Enum.to_list(1..20)
  end
end
