{:ok, _} = Application.ensure_all_started(:clay)

role = Clay.Hosted.role()
"/work/projects" = Application.fetch_env!(:clay, :workspace)
children = Supervisor.which_children(Clay.Supervisor) |> Enum.map(&elem(&1, 0))

case role do
  :control ->
    true = Clay.Repo in children
    true = ClayWeb.Endpoint in children
    true = Oban in children
    false = ClayGateway.Endpoint in children
    false = Clay.Gateway.Repo in children

    try do
      Clay.Gateway.Repo.check_role!(Ecto.Adapter.lookup_meta(Clay.Repo).pid)
      raise "Gateway accepted the control login"
    rescue
      error in RuntimeError ->
        "Gateway Repo requires a nonprivileged clay_gateway login" = error.message
    end

  :gateway ->
    true = Clay.Gateway.Repo in children
    true = ClayGateway.Endpoint in children
    false = ClayWeb.Endpoint in children
    false = Clay.Repo in children
    false = Oban in children
    false = Clay.AgentSup in children
    false = Clay.Plugins.Registry in children

    {:ok, %{rows: [["clay_gateway"]]}} =
      Ecto.Adapters.SQL.query(Clay.Gateway.Repo, "SELECT current_user")

    {:error, %Postgrex.Error{postgres: %{code: :insufficient_privilege}}} =
      Ecto.Adapters.SQL.query(Clay.Gateway.Repo, "SELECT * FROM users LIMIT 0")

    false = ClayGateway.Endpoint.config(:http)
    444 = ClayGateway.Endpoint.config(:https)[:port]

  :worker ->
    false = ClayWeb.Endpoint in children
    false = ClayGateway.Endpoint in children
    false = Clay.Repo in children
    false = Clay.Gateway.Repo in children
    false = Oban in children
    false = DNSCluster in children
    true = Clay.AgentSup in children
    true = Map.has_key?(Clay.Plugins.Registry.catalog().plugins, "bosl2")
    true = File.dir?(Path.join(Application.fetch_env!(:clay, :py_project), ".venv"))
    true = File.dir?(Clay.Plugins.Runner.sdk_dir())
    {:ok, %{"event" => "done"}} = Clay.Cli.py(["mat", "--out", "/work/mat.png"])
end

{Clay.Application, beam, _} = :code.get_object_code(Clay.Application)
release_root = Path.expand("../..", Application.app_dir(:clay))

release_files =
  release_root
  |> Path.join("**/*")
  |> Path.wildcard(match_dot: true)
  |> Enum.filter(&File.regular?/1)
  |> Enum.sort()
  |> Enum.map(fn path ->
    {Path.relative_to(path, release_root), :crypto.hash(:sha256, File.read!(path))}
  end)

report = %{
  role: role,
  distributed: Node.alive?(),
  distribution: System.fetch_env!("RELEASE_DISTRIBUTION"),
  runtime_cookie_sha256:
    Base.encode16(:crypto.hash(:sha256, Atom.to_string(Node.get_cookie())), case: :lower),
  baked_cookie_sha256:
    Base.encode16(:crypto.hash(:sha256, File.read!(Path.join(release_root, "releases/COOKIE"))),
      case: :lower
    ),
  children: Enum.map(children, &inspect/1),
  application_sha256: Base.encode16(:crypto.hash(:sha256, beam), case: :lower),
  release_sha256:
    Base.encode16(:crypto.hash(:sha256, :erlang.term_to_binary(release_files)), case: :lower),
  otp: System.otp_release()
}

File.write!("/work/boot.json", Jason.encode!(report))
IO.puts("ROLE_READY #{role}")

receive do
  :stop -> :ok
end
