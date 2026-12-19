defmodule Clay.FitClaimsTest do
  # shared: application config claude, fit_claims, workspace is global
  use Clay.DataCase, async: false
  @moduletag area: :geometry

  alias Clay.{Agent, Chat, FitClaims, History, Project, Projects, Repo, Scene, Usage}
  alias Clay.Accounts.Scope
  alias Clay.FitClaims.Claim
  alias Clay.Scene.Object
  alias Clay.Usage.Grant

  import Clay.AccountsFixtures
  import Ecto.Query

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    tasks = Clay.TestTasks.snapshot()
    previous = Application.fetch_env!(:clay, :workspace)
    caps = Application.fetch_env!(:clay, :fit_claims)
    Application.put_env(:clay, :workspace, tmp)

    on_exit(fn ->
      Clay.TestTasks.cleanup(tasks)
      Application.put_env(:clay, :workspace, previous)
      Application.put_env(:clay, :fit_claims, caps)
    end)

    scope = Scope.for_user(user_fixture())
    tenant = scope.tenant_id
    start = DateTime.add(DateTime.utc_now(), -60, :second)
    finish = DateTime.shift(start, month: 1)
    {:ok, _} = Usage.configure_account(tenant, :pro, start, finish)
    {:ok, _} = Usage.grant(tenant, :allowance, 750, "monthly", start, finish)
    {:ok, _} = Usage.grant(tenant, :fit, 50, "monthly-fit", start, finish)

    %{
      scope: scope,
      tenant: tenant,
      session: Ecto.UUID.generate(),
      project: build_project(scope, "Tape holder")
    }
  end

  # Parts lid, base, clip and hook, a fixture, and photos of the mat and of a desk.
  defp build_project(scope, name) do
    {:ok, project} = Projects.create(scope, name)

    # base and clip share common.scad, so changing it changes both.
    objects =
      for id <- ~w(lid base clip hook) do
        body = if id in ~w(base clip), do: "include <common.scad>\ncube(w);\n", else: "cube(5);\n"
        File.write!(Path.join(project.dir, "#{id}.scad"), body)
        %{"id" => id, "role" => "part", "source" => %{"type" => "scad", "file" => "#{id}.scad"}}
      end

    File.write!(Path.join(project.dir, "common.scad"), "w = 10;\n")

    tool = %{
      "id" => "tape",
      "role" => "fixture",
      "source" => %{"type" => "primitive", "shape" => "box", "size" => [40, 20, 50]}
    }

    File.write!(
      Path.join(project.dir, ".clay/scene.json"),
      Jason.encode!(%{"version" => 1, "objects" => objects ++ [tool]})
    )

    fixtures = Application.app_dir(:clay, "priv/static/gallery/fit-coupon")

    File.cp!(
      Path.join(fixtures, "clay-mat-a4.png"),
      Path.join(project.dir, ".clay/media/mat.png")
    )

    File.cp!(Path.join(fixtures, "holes.png"), Path.join(project.dir, ".clay/media/desk.png"))
    project
  end

  defp request(tenant, session, cost) do
    id = Ecto.UUID.generate()
    {:ok, _} = Usage.reserve(tenant, session, id, 20)
    {:ok, _} = Usage.settle(tenant, id, cost, provider_request_id: "response-#{id}")
    id
  end

  defp edit(project, file, line), do: File.write!(Path.join(project.dir, file), line, [:append])

  # Each paid grant's {kind, credits, remaining}, soonest to expire first.
  defp grants(tenant) do
    Repo.all(
      from g in Grant,
        where: g.tenant_id == ^tenant and g.kind in ~w(allowance top_up),
        order_by: g.expires_at,
        select: {g.kind, g.credits, g.remaining}
    )
    |> Enum.map(fn {kind, credits, remaining} ->
      {kind, Decimal.to_integer(Decimal.normalize(credits)),
       Decimal.to_integer(Decimal.normalize(remaining))}
    end)
  end

  # A distinct photo of the mat: one photo opens one claim.
  defp photo(project, n) do
    path = ".clay/media/mat-#{n}.png"

    File.write!(Path.join(project.dir, path), [
      File.read!(Path.join(project.dir, ".clay/media/mat.png")),
      "#{n}"
    ])

    path
  end

  # One turn on the project: its model requests in `session` cost `costs`,
  # then `files` change. Returns what settling the turn's revision `n` does,
  # with those requests as its cost, as a hosted turn's are.
  defp turn(project, session, costs, files, n \\ 2) do
    before = FitClaims.snapshot(project)
    started = DateTime.utc_now()
    requests = for cost <- costs, do: request(project.tenant_id, session, cost)
    for file <- files, do: edit(project, file, "cube(#{n});\n")
    settle(project, before, requests, started, n)
  end

  defp settle(_project, nil, _requests, _started, _n), do: :none

  defp settle(project, before, requests, started, n) do
    changed = FitClaims.changed(before, FitClaims.snapshot(project))
    FitClaims.settle_changed(project, Scene.load(project).objects, changed, requests, n, started)
  end

  # Another turn settles `claim` as soon as this process next reads a claim.
  defp settle_after_next_read(claim) do
    id = "settled-meanwhile-#{inspect(make_ref())}"
    test = self()

    handler = fn _event, _measurements, metadata, _config ->
      if self() == test and metadata.source == "fit_claims" do
        :telemetry.detach(id)
        settled = from(c in Claim, where: c.id == ^claim.id)
        Repo.update_all(settled, set: [settled_at: DateTime.utc_now()])
      end
    end

    :ok = :telemetry.attach(id, [:clay, :repo, :query], handler, nil)
    on_exit(fn -> :telemetry.detach(id) end)
  end

  # Points Clay.Agent at a fake Claude CLI that rewrites `file` and reports `cost` dollars.
  defp fake_claude(project, file, cost) do
    claude = Application.fetch_env!(:clay, :claude)
    on_exit(fn -> Application.put_env(:clay, :claude, claude) end)
    fake = Path.join(project.dir, "../fake_claude_#{System.unique_integer([:positive])}")

    events = [
      %{"type" => "system", "subtype" => "init", "session_id" => "fake"},
      %{
        "type" => "assistant",
        "message" => %{"content" => [%{"type" => "text", "text" => "Changed #{file}."}]}
      },
      if(cost,
        do: %{
          "type" => "result",
          "is_error" => false,
          "total_cost_usd" => cost,
          "usage" => %{"input_tokens" => 1, "output_tokens" => 1}
        },
        else: %{"type" => "result", "is_error" => false}
      )
    ]

    File.write!(
      fake,
      "#!/bin/sh\necho 'cube(#{System.unique_integer([:positive])});' > #{file}\n" <>
        Enum.map_join(events, "\n", &"echo '#{Jason.encode!(&1)}'") <> "\n"
    )

    File.chmod!(fake, 0o755)
    Application.put_env(:clay, :claude, fake)
  end

  defp open_checked(_scope, project, part, photo) do
    fields = %{
      part_id: part,
      photo: photo,
      paper: "a4",
      photo_sha256:
        Base.encode16(:crypto.hash(:sha256, File.read!(Path.join(project.dir, photo))),
          case: :lower
        )
    }

    with {:ok, claim} <- FitClaims.open_checked(project, Scene.load(project).objects, fields) do
      FitClaims.alert_on_burst(claim)
      {:ok, claim}
    end
  end

  @tag :clay_py
  test "a claim needs a printed part and its own photo on the mat", %{scope: s, project: p} do
    assert {:error, "No Clay mat markers found" <> _} =
             FitClaims.open(s, p, "lid", ".clay/media/desk.png")

    assert {:error, "tape is a fixture, not a printed part" <> _} =
             FitClaims.open(s, p, "tape", ".clay/media/mat.png")

    assert {:error, "There's no part \"lip\"" <> _} =
             FitClaims.open(s, p, "lip", ".clay/media/mat.png")

    assert {:ok, claim} = FitClaims.open(s, p, "lid", ".clay/media/mat.png")
    assert %{part_id: "lid", paper: "a4", settled_at: nil} = claim
    assert claim.photo_sha256 =~ ~r/^[0-9a-f]{64}$/

    assert {:error, "lid already has a fit claim" <> _} =
             open_checked(s, p, "lid", photo(p, 1))

    File.cp!(Path.join(p.dir, ".clay/media/mat.png"), Path.join(p.dir, ".clay/media/again.png"))
    {:ok, other} = Projects.create(s, "Shelf")
    File.cp!(Path.join(p.dir, ".clay/scene.json"), Path.join(other.dir, ".clay/scene.json"))
    File.cp!(Path.join(p.dir, ".clay/media/mat.png"), Path.join(other.dir, ".clay/media/mat.png"))

    for {project, part} <- [{p, "base"}, {other, "lid"}] do
      photo = if project == p, do: ".clay/media/again.png", else: ".clay/media/mat.png"

      assert {:error, "That photo already opened a fit claim." <> _} =
               open_checked(s, project, part, photo)
    end

    assert {:ok, _} = open_checked(s, p, "base", photo(p, 2))
  end

  test "a turn on a different part is refused; the claimed part's comes back from fit credit",
       %{scope: s, tenant: t, session: session, project: p} do
    {:ok, claim} = open_checked(s, p, "lid", ".clay/media/mat.png")

    assert turn(p, session, ["8"], ["base.scad"]) == :none

    assert {:error, %Claim{id: id},
            "This change also touched base. A fit claim covers lid alone, so ask for a change to lid only to use it."} =
             turn(p, session, ["3"], ["lid.scad", "base.scad"])

    assert id == claim.id
    assert %{settled_at: nil} = Repo.get!(Claim, claim.id)
    assert Decimal.equal?(Usage.balance(t), 739)

    assert {:ok, settled} = turn(p, session, ["8"], ["lid.scad"], 4)
    assert %{id: ^id, revision: 4} = settled
    assert Decimal.equal?(settled.credits, 8)
    assert Decimal.equal?(Usage.balance(t), 739)
    assert Decimal.equal?(Usage.balance(t, fit: true), 42)

    sum = fn kind ->
      t
      |> Usage.entries()
      |> Enum.filter(&(&1["kind"] == kind))
      |> Enum.map(&Decimal.new(&1["credits"]))
      |> Enum.reduce(Decimal.new(0), &Decimal.add/2)
    end

    assert Decimal.equal?(sum.("grant"), 800)
    assert Decimal.equal?(sum.("fit_claim"), 0)

    assert turn(p, session, ["8"], ["lid.scad"]) == :none
  end

  test "the monthly cap holds under repeated claims",
       %{scope: s, tenant: t, session: session, project: p} do
    Application.put_env(:clay, :fit_claims, %{
      "monthly_credits" => %{"pro" => "20"},
      "weekly_alert_after" => 10
    })

    refunds =
      for {part, n} <- Enum.with_index(~w(lid base clip)) do
        {:ok, _} = open_checked(s, p, part, photo(p, n))
        {:ok, settled} = turn(p, session, ["8"], ["#{part}.scad"])
        settled.credits
      end

    assert Enum.map(refunds, &Decimal.to_string(Decimal.normalize(&1))) == ~w(8 8 4)
    assert Decimal.equal?(Usage.balance(t, fit: true), 30)

    assert {:error, "This month's fit credit is used up." <> _} =
             open_checked(s, p, "hook", photo(p, 3))

    Application.put_env(:clay, :fit_claims, %{
      "monthly_credits" => %{"credits" => "10"},
      "weekly_alert_after" => 10
    })

    assert {:error, "Fit claims come with credit packs and Pro."} =
             open_checked(s, p, "hook", photo(p, 3))
  end

  test "the cap holds when claims settle at the same time", %{scope: s, tenant: t} do
    Application.put_env(:clay, :fit_claims, %{
      "monthly_credits" => %{"pro" => "20"},
      "weekly_alert_after" => 10
    })

    turns =
      for n <- 1..4 do
        project = build_project(s, "Holder #{n}")
        {:ok, _} = open_checked(s, project, "lid", photo(project, n))
        session = Ecto.UUID.generate()
        before = FitClaims.snapshot(project)
        started = DateTime.utc_now()
        requests = [request(t, session, "8")]
        # A pro tenant runs two sessions at a time.
        {:ok, :closed} = Usage.close_session(t, session)
        edit(project, "lid.scad", "cube(#{n});\n")
        {project, before, requests, started}
      end

    refunds =
      turns
      |> Task.async_stream(fn {project, before, requests, started} ->
        {:ok, claim} = settle(project, before, requests, started, 2)
        claim.credits
      end)
      |> Enum.map(fn {:ok, credits} -> credits end)

    assert refunds |> Enum.reduce(&Decimal.add/2) |> Decimal.equal?(20)
    assert Decimal.equal?(Usage.balance(t, fit: true), 30)
  end

  test "a turn whose claim another turn settled first settles nothing and says nothing",
       %{scope: s, tenant: t, session: session, project: p} do
    {:ok, claim} = open_checked(s, p, "lid", ".clay/media/mat.png")
    before = FitClaims.snapshot(p)
    started = DateTime.utc_now()
    requests = [request(t, session, "3")]
    edit(p, "lid.scad", "cube(2);\n")
    changed = FitClaims.changed(before, FitClaims.snapshot(p))
    objects = Scene.load(p).objects
    settle_after_next_read(claim)

    assert FitClaims.settle_changed(p, objects, changed, requests, 2, started) == :none
    assert %{reservation_ids: [], revision: nil} = Repo.get!(Claim, claim.id)
    assert Decimal.equal?(Usage.balance(t, fit: true), 50)
  end

  test "a credit pack's claims are bounded by its fit credit, not a monthly cap",
       %{scope: s, tenant: t, session: session, project: p} do
    # Begun a minute ago: the ledger reads Postgres's clock, which may trail this one.
    start = DateTime.add(DateTime.utc_now(), -1, :minute)
    {:ok, _} = Usage.configure_account(t, :credits, start, DateTime.shift(start, month: 1))

    Repo.update_all(from(g in Grant, where: g.tenant_id == ^t and g.kind == "fit"),
      set: [remaining: 0]
    )

    {:ok, _} = Usage.top_up(t, :workshop, "pack")
    assert Decimal.equal?(Usage.balance(t, fit: true), "27.5")

    refunds =
      for {part, n} <- Enum.with_index(~w(lid base clip hook)) do
        {:ok, _} = open_checked(s, p, part, photo(p, n))
        {:ok, settled} = turn(p, session, ["8"], ["#{part}.scad"])
        Decimal.to_string(Decimal.normalize(settled.credits))
      end

    assert refunds == ~w(8 8 8 3.5)
    assert Decimal.equal?(Usage.balance(t, fit: true), 0)
  end

  test "a partial refund goes back to the grant that expires first",
       %{scope: s, tenant: t, session: session, project: p} do
    {:ok, _} = open_checked(s, p, "lid", photo(p, 0))
    {:ok, _} = Usage.top_up(t, :starter, "pack")
    allowance = from(g in Grant, where: g.tenant_id == ^t and g.kind == "allowance")
    Repo.update_all(allowance, set: [remaining: 4])
    fit = from(g in Grant, where: g.tenant_id == ^t)
    Repo.update_all(where(fit, kind: "fit"), set: [remaining: 5])
    Repo.update_all(where(fit, kind: "pack_fit"), set: [remaining: 0])

    # The request takes the allowance's last 4, then 4 of the pack; 5 come back.
    assert {:ok, %{credits: credits}} = turn(p, session, ["8"], ["lid.scad"])
    assert Decimal.equal?(credits, 5)
    assert grants(t) == [{"allowance", 750, 4}, {"top_up", 100, 97}]
  end

  test "a claim gives back no more than the fit credit left",
       %{scope: s, tenant: t, session: session, project: p} do
    {:ok, _} = open_checked(s, p, "lid", photo(p, 0))

    Repo.update_all(from(g in Grant, where: g.tenant_id == ^t and g.kind == "fit"),
      set: [remaining: 3]
    )

    assert {:ok, settled} = turn(p, session, ["8"], ["lid.scad"])
    assert Decimal.equal?(settled.credits, 3)
    assert Decimal.equal?(Usage.balance(t, fit: true), 0)

    assert {:error, "There's no fit credit on your account right now."} =
             open_checked(s, p, "base", photo(p, 1))
  end

  test "credit goes back to the live grants the turn drew on, as much as it took from each",
       %{scope: s, tenant: t, session: session, project: p} do
    {:ok, _} = open_checked(s, p, "lid", photo(p, 0))
    {:ok, _} = open_checked(s, p, "base", photo(p, 1))
    {:ok, _} = Usage.top_up(t, :starter, "pack")
    allowance = from(g in Grant, where: g.tenant_id == ^t and g.kind == "allowance")

    # The pack pays 5 before the turn; the turn's request takes the allowance's
    # last 4 first, then 4 of the pack.
    Repo.update_all(allowance, set: [remaining: 0])
    request(t, session, "5")
    Repo.update_all(allowance, set: [remaining: 4])

    assert {:ok, %{credits: credits}} = turn(p, session, ["8"], ["lid.scad"])
    assert Decimal.equal?(credits, 8)
    assert grants(t) == [{"allowance", 750, 4}, {"top_up", 100, 95}]

    # Credit that would land on a grant that expired since is lost, not moved.
    fit = Usage.balance(t, fit: true)
    before = FitClaims.snapshot(p)
    started = DateTime.utc_now()
    requests = [request(t, session, "8")]
    edit(p, "base.scad", "cube(3);\n")

    Repo.update_all(
      from(g in Grant, where: g.tenant_id == ^t and g.kind in ~w(allowance top_up)),
      set: [
        starts_at: DateTime.add(DateTime.utc_now(), -2, :second),
        expires_at: DateTime.add(DateTime.utc_now(), -1, :second)
      ]
    )

    assert {:ok, %{credits: credits}} = settle(p, before, requests, started, 3)
    assert Decimal.equal?(credits, 0)
    assert Decimal.equal?(Usage.balance(t, fit: true), fit)
  end

  test "a turn's requests settle one claim", %{scope: s, session: session, project: p} do
    {:ok, _} = open_checked(s, p, "lid", photo(p, 0))
    {:ok, base} = open_checked(s, p, "base", photo(p, 1))
    before = FitClaims.snapshot(p)
    started = DateTime.utc_now()
    requests = [request(s.tenant_id, session, "8")]
    edit(p, "lid.scad", "cube(6);\n")
    assert {:ok, _} = settle(p, before, requests, started, 2)

    before = FitClaims.snapshot(p)
    edit(p, "base.scad", "cube(6);\n")

    assert {:error, %Claim{id: id} = claim, message} = settle(p, before, requests, started, 3)

    assert id == base.id
    assert message == "The requests behind this change already settled another fit claim."

    assert %{tone: "warn", title: "Fit claim still open: base", text: ^message} =
             FitClaims.chat_entry(p, claim, message)
  end

  test "a claim beyond the weekly limit raises the security alarm", %{scope: s, project: p} do
    ref = make_ref()
    me = self()

    :telemetry.attach(
      "fit-claims-test-#{inspect(ref)}",
      [:clay, :fit_claims, :limit_breach],
      fn _event, measurements, _metadata, _ -> send(me, {:breach, measurements}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach("fit-claims-test-#{inspect(ref)}") end)

    for {part, n} <- [{"lid", 0}, {"base", 1}] do
      {:ok, _} = open_checked(s, p, part, photo(p, n))
      refute_received {:breach, _}
    end

    {:ok, _} = open_checked(s, p, "clip", photo(p, 2))
    assert_received {:breach, %{count: 1}}
  end

  describe "at the end of an agent turn" do
    test "no snapshot without an open claim", %{project: p} do
      assert FitClaims.snapshot(p) == nil
      assert FitClaims.settle_turn(p, nil, DateTime.utc_now(), 1) == :none
    end

    test "a local turn settles the claim for nothing, whatever the ledger shows during it",
         %{scope: s, tenant: t, session: session, project: p} do
      {:ok, claim} = open_checked(s, p, "lid", ".clay/media/mat.png")
      started = DateTime.utc_now()
      before = FitClaims.snapshot(p)

      assert FitClaims.settle_turn(p, before, started, 3) == :none

      request(t, session, "2")
      edit(p, "lid.scad", "translate([0, 0, 5]) cube(4);\n")

      assert {:ok, settled} = FitClaims.settle_turn(p, before, started, 3)
      assert %{id: id, revision: 3, reservation_ids: []} = settled
      assert id == claim.id
      assert Decimal.equal?(settled.credits, 0)
      assert Decimal.equal?(Usage.balance(t, fit: true), 50)
      assert FitClaims.snapshot(p) == nil
    end

    test "a turn that changed what another part includes leaves the claim open",
         %{scope: s, project: p} do
      {:ok, claim} = open_checked(s, p, "base", ".clay/media/mat.png")
      before = FitClaims.snapshot(p)
      edit(p, "common.scad", "w = 9;\n")

      assert {:error, %Claim{id: id}, "This change also touched clip." <> _} =
               FitClaims.settle_turn(p, before, DateTime.utc_now(), 2)

      assert id == claim.id
      assert %{settled_at: nil} = Repo.get!(Claim, claim.id)
    end

    test "an include cycle through a subdirectory settles",
         %{scope: s, session: session, project: p} do
      File.mkdir_p!(Path.join(p.dir, "lib"))
      File.write!(Path.join(p.dir, "lid.scad"), "include <lib/common.scad>\ncube(w);\n")
      File.write!(Path.join(p.dir, "lib/common.scad"), "use <../lid.scad>\nw = 5;\n")
      {:ok, _} = open_checked(s, p, "lid", ".clay/media/mat.png")

      assert {:ok, %{part_id: "lid", credits: credits}} =
               turn(p, session, ["2"], ["lib/common.scad"])

      assert Decimal.equal?(credits, 2)
    end

    test "a refusal names three of the other parts, each cut short",
         %{scope: s, session: session, project: p} do
      scene = Path.join(p.dir, ".clay/scene.json")
      map = Jason.decode!(File.read!(scene))
      name = String.duplicate("A very long part name ", 20)

      pegs =
        for n <- 1..4 do
          File.write!(Path.join(p.dir, "peg#{n}.scad"), "cube(1);\n")
          source = %{"type" => "scad", "file" => "peg#{n}.scad"}
          %{"id" => "peg#{n}", "name" => name, "role" => "part", "source" => source}
        end

      File.write!(scene, Jason.encode!(%{map | "objects" => map["objects"] ++ pegs}))
      {:ok, _} = open_checked(s, p, "lid", ".clay/media/mat.png")
      pegs = for n <- 1..4, do: "peg#{n}.scad"

      assert {:error, _, "This change also touched " <> text} =
               turn(p, session, [], ["lid.scad" | pegs])

      [listed, _rest] = String.split(text, " and 1 more.", parts: 2)
      assert [_, _, _] = names = String.split(listed, ", ")
      assert Enum.all?(names, &(String.length(&1) == 80 and String.ends_with?(&1, "…")))
    end

    test "a turn that changed a file another part imports or reads as a surface leaves the claim open",
         %{scope: s, session: session, project: p} do
      File.write!(Path.join(p.dir, "hook.scad"), ~s|import("shapes/hook.stl");\n|)
      File.mkdir_p!(Path.join(p.dir, "shapes"))
      File.write!(Path.join(p.dir, "shapes/hook.stl"), "solid hook\nendsolid hook\n")

      File.write!(
        Path.join(p.dir, "clip.scad"),
        ~s|surface(file = "relief.dat", center = true);\n|
      )

      File.write!(Path.join(p.dir, "relief.dat"), "0 1\n1 0\n")
      {:ok, _} = open_checked(s, p, "lid", ".clay/media/mat.png")

      assert {:error, _, "This change also touched hook." <> _} =
               turn(p, session, [], ["lid.scad", "shapes/hook.stl"])

      assert {:error, _, "This change also touched clip." <> _} =
               turn(p, session, [], ["lid.scad", "relief.dat"])
    end

    test "Clay.Agent settles the claim when the turn's revision is saved", %{scope: s, project: p} do
      test = self()

      Clay.Test.Hosted.put_env(:agent_guard_check, fn _ ->
        calls = Agent.turn(p.id)
        turn = Registry.lookup(Clay.AgentRegistry, {:studio_turn, p.id})
        send(test, {:turn_at_check, calls, turn})
        send(test, :assembly_checked)
        {:ok, %{"summary" => "Check complete."}}
      end)

      {:ok, claim} = open_checked(s, p, "lid", ".clay/media/mat.png")
      {:ok, _} = History.checkpoint(p, "Printed", "user")
      fake_claude(p, "lid.scad", nil)

      start_supervised!({Agent, p.id})
      Chat.subscribe(Project.key(p))
      :ok = Agent.send_message(p.id, "The printed lid didn't fit: too tight")
      assert_receive {:agent, :idle}, 60_000
      assert_receive {:chat, %{"kind" => "fit_claim"} = entry}, 60_000

      assert_received :assembly_checked
      # The agent's process is gone while the closing check runs: the turn is still
      # the project's, but a tool call it left behind may no longer write.
      assert_received {:turn_at_check, nil, [{_, turn}]} when is_binary(turn)
      assert %{"tone" => "pass", "title" => "Fit claim settled: lid"} = entry
      assert %{settled_at: %DateTime{}, revision: 2} = Repo.get!(Claim, claim.id)
    end

    test "a turn continued after an allowance pause settles as one change",
         %{scope: s, project: p} do
      test = self()

      Clay.Test.Hosted.put_env(:agent_guard_check, fn _ ->
        send(test, :assembly_checked)
        {:ok, %{"summary" => "Check complete."}}
      end)

      {:ok, claim} = open_checked(s, p, "lid", ".clay/media/mat.png")
      {:ok, _} = History.checkpoint(p, "Printed", "user")
      start_supervised!({Agent, p.id})
      Chat.subscribe(Project.key(p))

      # The first half reaches the session's cost ceiling after changing base.
      fake_claude(p, "base.scad", 3.0)
      :ok = Agent.send_message(p.id, "The printed lid didn't fit: too tight")
      assert_receive {:agent, :idle}, 60_000
      assert %{"fit" => %{"objects" => %{"lid" => _}}} = Projects.get!(p.id).allowance_pause

      fake_claude(p, "lid.scad", 0.2)
      :ok = Agent.continue(p.id)
      assert_receive {:chat, %{"kind" => "fit_claim"} = entry}, 60_000

      assert_received :assembly_checked
      assert %{"tone" => "warn", "text" => "This change also touched base." <> _} = entry
      assert %{settled_at: nil} = Repo.get!(Claim, claim.id)
    end
  end

  describe "fingerprints/2" do
    setup do
      objects =
        for id <- ~w(lid base),
            do: %Object{id: id, role: "part", source: %{"type" => "scad", "file" => "#{id}.scad"}}

      %{objects: objects}
    end

    # Reports each path it's asked for to the test.
    defp reader(files) do
      test = self()

      fn file ->
        send(test, {:read, file})
        if body = files[file], do: {:crypto.hash(:sha256, body), body}
      end
    end

    defp reads(acc \\ []) do
      receive do
        {:read, file} -> reads([file | acc])
      after
        0 -> Enum.sort(acc)
      end
    end

    test "read each file once, however many ways it's reached", %{objects: objects} do
      files = %{
        "lid.scad" => "include <lib/common.scad>\n",
        "base.scad" => "include <./lib/../lib/common.scad>\nuse </etc/base.scad>\n",
        "lib/common.scad" => "use <../lid.scad>\nuse <../../outside.scad>\n"
      }

      assert {:ok, %{"lid" => lid, "base" => base}} =
               FitClaims.fingerprints(objects, reader(files))

      assert reads() == ["base.scad", "lib/common.scad", "lid.scad"]

      edited = Map.update!(files, "lib/common.scad", &(&1 <> "w = 1;\n"))
      assert {:ok, now} = FitClaims.fingerprints(objects, reader(edited))

      assert FitClaims.changed(%{"lid" => lid, "base" => base}, now) |> Enum.sort() ==
               ~w(base lid)
    end

    test "read include and use wherever OpenSCAD does", %{objects: [lid | _]} do
      lid_scad = """
      x = 1; include <a.scad>
      /* note */ use
        <b.scad> reuse <c.scad> // include <d.scad>
      include <e.scad
      """

      files = for file <- ~w(a b c d e), into: %{"lid.scad" => lid_scad}, do: {"#{file}.scad", ""}
      assert {:ok, _} = FitClaims.fingerprints([lid], reader(files))
      # d.scad is commented out; reading it anyway only makes lid's print stricter.
      assert reads() == ["a.scad", "b.scad", "d.scad", "lid.scad"]
    end

    test "read a worker's blank lines and unclosed includes in linear time",
         %{objects: [lid | _]} do
      # A pattern that rescanned the run from each line in it took hours on
      # this, as one that scanned on from each unclosed `<` would.
      blank = String.duplicate("\n", 200_000)
      # The `>` on the last line keeps PCRE from skipping the scan outright.
      unclosed = String.duplicate(" use <x", 25_000) <> "\n>"

      files = %{
        "lid.scad" => "include <base.scad>\n" <> blank <> "inclXde <a> include x>" <> unclosed,
        "base.scad" => "cube(5);\n"
      }

      read = reader(files)
      task = Task.async(fn -> FitClaims.fingerprints([lid], read) end)

      assert {:ok, {:ok, %{"lid" => _}}} = Task.yield(task, to_timeout(second: 5))
      assert reads() == ["base.scad", "lid.scad"]
    end

    test "give up on sources without end", %{objects: [lid | _]} do
      # Each file includes the next one: no cycle, and no end.
      read = fn "f" <> rest ->
        n = rest |> Path.rootname() |> String.to_integer()
        body = "include <f#{n + 1}.scad>\n"
        {:crypto.hash(:sha256, body), body}
      end

      lid = %{lid | source: %{"type" => "scad", "file" => "f0.scad"}}
      assert {:error, :too_many_sources} = FitClaims.fingerprints([lid], read)
    end
  end
end
