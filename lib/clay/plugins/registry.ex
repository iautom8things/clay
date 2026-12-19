defmodule Clay.Plugins.Registry do
  @moduledoc """
  Finds the plugins (docs/PLUGINS.md 4.1): reads every
  `<plugins_dir>/*/manifest.json` at boot and on `reload/0`. Valid manifests,
  the broken ones with their errors and the search index live in
  `:persistent_term`, so lookups cost nothing and work from any process. A
  reload also points `OPENSCADPATH` at the library plugins (4.9).

  Hosted startup reads only bundled first-party folders and refuses reloads.
  """

  use GenServer

  require Logger

  alias Clay.Plugins.{Libraries, Manifest, Search, Stale}

  @key {Clay.Plugins, :catalog}
  @empty %{plugins: %{}, broken: [], index: Search.index([]), fingerprint: nil}
  @bundled_root Path.expand("../../../plugins", __DIR__)
  @bundled ~w(bosl2 compliant curve_split emboss fit_bed gridfinity gridfinity_baseplate
              gridfinity_label lithophane mirror print_extras relief repair simplify split
              step_import texture thickness thread threadlib threads_scad tolerance)

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Reads the plugins folder again. Returns the catalog, or a hosted-mode error."
  def reload do
    with :ok <- Clay.Hosted.local_only() do
      GenServer.call(__MODULE__, :reload, to_timeout(minute: 1))
    end
  end

  @doc """
  `%{plugins: %{id => manifest}, broken: [{dir, errors}], index:, fingerprint:}`.
  Empty before the registry has started.
  """
  def catalog do
    catalog = :persistent_term.get(@key, @empty)

    if Clay.Hosted.enabled?() do
      plugins = Map.filter(catalog.plugins, fn {_id, m} -> bundled?(m) end)

      %{
        catalog
        | plugins: plugins,
          index: Search.index(Map.values(plugins)),
          broken: Enum.filter(catalog.broken, fn {dir, _} -> bundled?(%{"dir" => dir}) end),
          fingerprint: Libraries.fingerprint(Map.values(plugins))
      }
    else
      catalog
    end
  end

  @doc "Whether a plugin comes from a bundled first-party folder."
  def bundled?(%{"dir" => dir}),
    do: Enum.any?(@bundled, &(Path.expand(dir) == Path.join(bundled_dir(), &1)))

  def bundled?(_), do: false

  @doc "The plugins folder: bundled in hosted mode, otherwise config `:clay, :plugins_dir`."
  def dir,
    do:
      if(Clay.Hosted.enabled?(),
        do: bundled_dir(),
        else: Application.fetch_env!(:clay, :plugins_dir)
      )

  @doc "The first-party plugins folder: config `:clay, :bundled_plugins_dir`, else the source tree's."
  def bundled_dir, do: Application.get_env(:clay, :bundled_plugins_dir, @bundled_root)

  @impl GenServer
  def init(_opts) do
    Stale.init_cache()
    load()
    {:ok, %{}}
  end

  @impl GenServer
  def handle_call(:reload, _from, state) do
    case Clay.Hosted.local_only() do
      :ok -> {:reply, load(), state}
      error -> {:reply, error, state}
    end
  end

  defp load do
    {valid, broken} =
      dir()
      |> Path.join("*/manifest.json")
      |> Path.wildcard()
      |> Enum.map(&Path.dirname/1)
      |> Enum.filter(&(not Clay.Hosted.enabled?() or bundled?(%{"dir" => &1})))
      |> Enum.sort()
      |> Enum.map(&{&1, Manifest.load(&1)})
      |> Enum.split_with(&match?({_, {:ok, _}}, &1))

    plugins = Map.new(valid, fn {_dir, {:ok, m}} -> {m["id"], m} end)
    broken = for {dir, {:error, errors}} <- broken, do: {dir, errors}

    for {dir, errors} <- broken,
        do: Logger.notice("plugin #{Path.basename(dir)} is broken: #{Enum.join(errors, "; ")}")

    catalog = %{
      plugins: plugins,
      broken: broken,
      index: Search.index(Enum.sort_by(Map.values(plugins), & &1["id"])),
      fingerprint: Libraries.fingerprint(Map.values(plugins))
    }

    :persistent_term.put(@key, catalog)
    Libraries.put_env(Map.values(plugins))
    catalog
  end
end
