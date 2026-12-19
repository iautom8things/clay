defmodule Clay.TenantProjectsTest do
  # shared: application config plugins_dir, settings_file, workspace is global
  use Clay.DataCase, async: false
  @moduletag area: :runner
  alias Clay.{Accounts, Authz, Project, Projects, Settings}
  alias Clay.Accounts.Scope
  alias Clay.Projects.Record
  import Clay.AccountsFixtures

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    previous = Application.fetch_env!(:clay, :workspace)
    settings = Application.get_env(:clay, :settings_file)
    Application.put_env(:clay, :workspace, tmp)
    Application.put_env(:clay, :settings_file, Path.join(tmp, ".clay-settings.json"))

    on_exit(fn ->
      Application.put_env(:clay, :workspace, previous)
      Application.put_env(:clay, :settings_file, settings)
    end)

    %{
      owner: Accounts.local_owner!(),
      a: Scope.for_user(user_fixture()),
      b: Scope.for_user(user_fixture())
    }
  end

  @tag spec: ["clay.projects.repeatable_import"]
  test "backfill preserves all files, stable IDs and the existing owner's tenant", %{
    tmp_dir: tmp,
    owner: owner
  } do
    for name <- ["handmade", "existing_clay"] do
      File.mkdir_p!(Path.join(tmp, name))
      File.write!(Path.join([tmp, name, "part.scad"]), "cube(10);")
    end

    File.mkdir_p!(Path.join(tmp, "existing_clay/.clay"))

    File.write!(
      Path.join(tmp, "existing_clay/.clay/project.json"),
      Jason.encode!(%{title: "My design", main: "part.scad", agent_sessions: %{codex: "thread"}})
    )

    File.write!(
      Path.join(tmp, ".clay-settings.json"),
      Jason.encode!(%{printer: "a1mini", fits: %{}})
    )

    before = files(tmp)
    Projects.import_workspace!(owner)
    projects = Projects.list(Scope.for_user(owner))
    assert length(projects) == 2
    assert Enum.all?(projects, &(&1.tenant_id == owner.tenant_id))
    ids = Map.new(projects, &{&1.dir, &1.id})
    assert Enum.all?(Map.values(ids), &match?({:ok, _}, Ecto.UUID.cast(&1)))
    assert {:ok, existing} = Projects.get(Scope.for_user(owner), "existing_clay")
    assert existing.title == "My design"
    assert existing.agent_sessions == %{"codex" => "thread"}
    assert Authz.authorize(owner, :open, existing) == :ok
    assert Settings.default_printer(Scope.for_user(owner)) == "a1mini"
    Projects.import_workspace!(owner)
    assert Map.new(Projects.list(Scope.for_user(owner)), &{&1.dir, &1.id}) == ids
    assert files(tmp) == before
  end

  @tag spec: ["clay.projects.reject_invalid_import"]
  test "backfill refuses unsafe paths and rolls back every imported row", %{
    tmp_dir: tmp,
    owner: owner
  } do
    File.mkdir_p!(Path.join(tmp, "safe"))
    File.write!(Path.join(tmp, "safe/part.scad"), "cube(10);")
    File.mkdir_p!(Path.join(tmp, "unsafe/.clay"))
    File.ln_s!(Path.join(tmp, "safe/part.scad"), Path.join(tmp, "unsafe/.clay/project.json"))

    assert_raise MatchError, ~r/no match of right hand side value:\s+:error/, fn ->
      Projects.import_workspace!(owner)
    end

    assert Repo.aggregate(Record, :count) == 0
    assert File.read!(Path.join(tmp, "safe/part.scad")) == "cube(10);"
  end

  @tag spec: ["clay.projects.stable_identity"]
  test "sixteen-byte local slugs remain aliases rather than raw UUID bytes", %{owner: owner, a: a} do
    scope = Scope.for_user(owner)
    {:ok, project} = Projects.create(scope, "Pill bottle case")
    assert byte_size(project.slug) == 16
    assert {:ok, ^project} = Projects.get(scope, project.slug)
    assert {:ok, ^project} = Projects.get(project.slug)
    assert {:ok, ^project} = Projects.get(scope, project.id)
    assert {:error, :not_found} = Projects.get(a, project.slug)
  end

  @tag spec: ["clay.projects.reject_invalid_import"]
  test "malformed metadata aborts import without rewriting it", %{tmp_dir: tmp, owner: owner} do
    File.mkdir_p!(Path.join(tmp, "broken/.clay"))
    path = Path.join(tmp, "broken/.clay/project.json")
    File.write!(path, "{broken")
    assert_raise Jason.DecodeError, fn -> Projects.import_workspace!(owner) end
    assert Repo.aggregate(Record, :count) == 0
    assert File.read!(path) == "{broken"
  end

  @tag spec: "clay.drafting_areas.workspace_scan_before_transaction"
  test "invalid disk metadata fails before opening an import transaction", %{
    tmp_dir: tmp,
    owner: owner
  } do
    File.mkdir_p!(Path.join(tmp, "broken/.clay"))
    File.write!(Path.join(tmp, "broken/part.scad"), "cube(1);")
    File.write!(Path.join(tmp, "broken/.clay/project.json"), "{broken")
    owner_pid = self()
    ref = make_ref()

    :ok =
      :telemetry.attach(
        ref,
        [:clay, :repo, :query],
        fn _, _, meta, _ ->
          if self() == owner_pid and
               Regex.match?(
                 ~r/\A\s*(INSERT|UPDATE|DELETE|BEGIN|COMMIT|ROLLBACK|SAVEPOINT|RELEASE)\b/i,
                 meta.query
               ),
             do: send(owner_pid, {:import_write_or_transaction, meta.query})
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(ref) end)
    before = files(tmp)

    assert_raise Jason.DecodeError, fn -> Projects.import_workspace!(owner) end
    assert Repo.aggregate(Record, :count) == 0
    assert files(tmp) == before
    refute_received {:import_write_or_transaction, _sql}
  end

  test "imports never reclaim a project belonging to another tenant", %{
    tmp_dir: tmp,
    owner: owner,
    a: a
  } do
    dir = Path.join(tmp, "already_owned")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "part.scad"), "cube(10);")
    # Import must handle an already-owned legacy directory; create/3 chooses a new UUID directory.
    record = Repo.insert!(%Record{dir: dir, slug: "already_owned", tenant_id: a.tenant_id})
    Projects.import_workspace!(owner)
    assert Repo.get!(Record, record.id).tenant_id == a.tenant_id
    assert Projects.list(Scope.for_user(owner)) == []
  end

  @tag spec: ["clay.projects.stable_identity", "clay.project_access.tenant_boundary"]
  test "UUIDs separate identical labels and owners, including admin users", %{
    a: a,
    b: b,
    owner: owner
  } do
    {:ok, one} = Projects.create(a, "Same name")
    {:ok, two} = Projects.create(b, "Same name")
    assert one.slug == two.slug
    refute one.id == two.id
    refute one.dir == two.dir
    assert Enum.map(Projects.list(a), & &1.id) == [one.id]
    assert {:error, :not_found} = Projects.get(b, one.id)
    assert {:error, :forbidden} = Authz.authorize(owner, :open, one)
    assert {:error, :forbidden} = Authz.authorize(b, :write, one)
    assert Project.url(one, Project.main_path(one)) =~ "/files/#{one.id}/"
  end

  @tag spec: ["clay.project_access.persisted_ownership"]
  test "authorization rechecks persisted ownership", %{a: a, b: b} do
    {:ok, project} = Projects.create(a, "Moved owner")
    assert Authz.authorize(a, :write, project) == :ok

    Repo.get!(Record, project.id)
    |> Ecto.Changeset.change(tenant_id: b.tenant_id)
    |> Repo.update!()

    assert {:error, :forbidden} = Authz.authorize(a, :write, project)
    assert {:error, :forbidden} = Authz.authorize(nil, :open, project)
  end

  test "printers, fits and preferences belong to the tenant", %{a: a, b: b} do
    assert :ok = Settings.put_preferences(a, %{"printer" => "a1mini", "units" => "mm"})
    assert {:ok, %{"slip" => 0.17}} = Settings.put_fit(a, nil, "pla", %{"slip" => 0.17})
    assert Settings.default_printer(a) == "a1mini"
    assert Settings.default_printer(b) == "x1c"
    assert Settings.fit(a, nil, "pla")["source"] == "measured"
    assert Settings.fit(b, nil, "pla")["source"] == "default"
    refute Map.has_key?(Settings.preferences(b), "units")
    custom = %{"id" => "custom", "title" => "My printer", "bed" => [100, 100, 100]}
    assert :ok = Settings.put_preferences(a, %{"printers" => %{"custom" => custom}})
    assert Settings.printer(a, "custom") == custom
    refute Settings.printer(b, "custom")

    {:ok, own} = Projects.create(a, "Custom printer")
    {:ok, other} = Projects.create(b, "Custom printer")
    previous_plugins = Application.fetch_env!(:clay, :plugins_dir)
    Application.put_env(:clay, :plugins_dir, Path.expand("plugins"))
    Clay.Plugins.reload()

    on_exit(fn ->
      Application.put_env(:clay, :plugins_dir, previous_plugins)
      Clay.Plugins.reload()
    end)

    args = %{
      "plugin" => "fit_bed",
      "inputs" => %{"object" => "main"},
      "params" => %{"printer" => "custom"}
    }

    assert {:ok, %{params: %{"printer" => "custom"}}} = Clay.Plugins.Run.plan(own, args)
    assert {:error, reason} = Clay.Plugins.Run.plan(other, args)
    assert reason =~ "isn't a printer"
    [export] = Enum.filter(Clay.MCP.Tools.Export.definitions(), &(&1.name == "export_print"))
    refute Map.has_key?(export.inputSchema.properties.printer, :enum)
  end

  defp files(root) do
    for path <- Path.wildcard(Path.join(root, "**/*"), match_dot: true),
        File.regular?(path),
        into: %{},
        do: {Path.relative_to(path, root), File.read!(path)}
  end
end
