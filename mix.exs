defmodule Clay.MixProject do
  use Mix.Project

  def project do
    service? = Mix.env() == :dev and local_service?(__DIR__)

    [
      app: :clay,
      # HEEx embeds debug annotations at compile time. Never share those BEAMs.
      build_path: if(service?, do: "_build/service", else: "_build"),
      version: "0.1.0",
      elixir: "~> 1.15",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      aliases: aliases(),
      deps: deps(),
      compilers: [:phoenix_live_view] ++ Mix.compilers(),
      listeners: if(service?, do: [], else: [Phoenix.CodeReloader]),
      releases: [clay: [cookie: Base.encode32(:crypto.strong_rand_bytes(40)), overwrite: true]]
    ]
  end

  def local_service?(checkout) do
    case System.get_env("CLAY_SERVICE") do
      "true" ->
        true

      "false" ->
        false

      nil ->
        System.get_env("XPC_SERVICE_NAME") == "com.iautom8things.clay" and
          File.dir?(Path.join(checkout, ".git"))

      _ ->
        raise "CLAY_SERVICE must be true or false"
    end
  end

  # Configuration for the OTP application.
  #
  # Type `mix help compile.app` for more information.
  def application do
    [
      mod: {Clay.Application, []},
      extra_applications: [:logger, :runtime_tools, :xmerl, :public_key]
    ]
  end

  def cli do
    [
      preferred_envs: [precommit: :test, "test.full": :test, gates: :test]
    ]
  end

  # Specifies which paths to compile per environment.
  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  # Specifies your project dependencies.
  #
  # Type `mix help deps` for examples and options.
  defp deps do
    [
      {:swoosh, "~> 1.28"},
      {:gen_smtp, "~> 1.3"},
      {:phoenix, "~> 1.8.4"},
      {:phoenix_ecto, "~> 4.6"},
      {:ecto_sql, "~> 3.13"},
      {:postgrex, "~> 0.21"},
      {:oban, "~> 2.20"},
      {:phoenix_html, "~> 4.1"},
      {:phoenix_live_reload, "~> 1.2", only: :dev},
      {:phoenix_live_view, "~> 1.1.0"},
      {:lazy_html, ">= 0.1.0", only: :test},
      {:stream_data, "~> 1.2", only: :test},
      {:esbuild, "~> 0.10", runtime: Mix.env() == :dev},
      {:tailwind, "~> 0.3", runtime: Mix.env() == :dev},
      {:heroicons,
       github: "tailwindlabs/heroicons",
       tag: "v2.2.0",
       sparse: "optimized",
       app: false,
       compile: false,
       depth: 1},
      {:telemetry_metrics, "~> 1.0"},
      {:telemetry_poller, "~> 1.0"},
      {:jason, "~> 1.2"},
      {:req, "~> 0.5"},
      {:mint_web_socket, "~> 1.0"},
      {:dns_cluster, "~> 0.2.0"},
      {:bandit, "~> 1.5"},
      {:mdex, "~> 0.9"},
      {:ancora, "~> 1.0", only: [:dev, :test], runtime: false}
    ]
  end

  # Aliases are shortcuts or tasks specific to the current project.
  # For example, to install project dependencies and perform other setup tasks, run:
  #
  #     $ mix setup
  #
  # See the documentation for `Mix` for more info on aliases.
  # Recent macOS kills the downloaded tailwind/esbuild binaries until they are ad-hoc signed.
  defp sign_binaries(_) do
    if match?({:unix, :darwin}, :os.type()) do
      for bin <- [Tailwind.bin_path(), Esbuild.bin_path()],
          File.regular?(bin),
          do: System.cmd("codesign", ["--force", "-s", "-", bin], stderr_to_stdout: true)
    end
  end

  defp aliases do
    [
      compile: [&build_download_reader/1, "compile"],
      setup: ["deps.get", "ecto.setup", "assets.setup", "assets.build", "cmd make agent-sdk"],
      "ecto.setup": ["ecto.create", "ecto.migrate"],
      "ecto.reset": ["ecto.drop", "ecto.setup"],
      test: ["ecto.create --quiet", "ecto.migrate --quiet", "test"],
      "assets.setup": [
        "tailwind.install --if-missing",
        "esbuild.install --if-missing",
        &sign_binaries/1
      ],
      "assets.build": ["compile", "tailwind clay", "esbuild clay", "esbuild sketch"],
      "assets.deploy": [
        "tailwind clay --minify",
        "esbuild clay --minify",
        "phx.digest"
      ],
      precommit: [
        "compile --warnings-as-errors",
        "format --check-formatted",
        "cmd env CLAY_SKIP_COMPILE=1 bin/test-parallel --exclude integration"
      ],
      "test.full": [
        "compile --warnings-as-errors",
        "format --check-formatted",
        "cmd env CLAY_SKIP_COMPILE=1 bin/test-parallel"
      ]
    ]
  end

  defp build_download_reader(_args) do
    source = "priv/native/download_reader.c"
    executable = "priv/native/download-reader"

    # Ecto's test aliases also invoke compile in each parallel partition.
    if Mix.Utils.stale?([source], [executable]) do
      {output, status} =
        System.cmd(
          System.get_env("CC", "cc"),
          ["-std=c11", "-O2", "-Wall", "-Wextra", "-Werror", source, "-o", executable],
          stderr_to_stdout: true
        )

      if status != 0, do: Mix.raise("Download reader compilation failed: #{output}")
    end
  end
end
