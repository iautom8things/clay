defmodule Clay.Plugins.Registry do
  @moduledoc """
  Finds the plugins (docs/PLUGINS.md 4.1): reads every
  `<plugins_dir>/*/manifest.json` at boot and on `reload/0`. Valid manifests,
  the broken ones with their errors and the search index live in
  `:persistent_term`, so lookups cost nothing and work from any process. A
  reload also points `OPENSCADPATH` at the library plugins (4.9).
  """

  use GenServer

  require Logger

  alias Clay.Plugins.{Libraries, Manifest, Search, Stale}

  @key {Clay.Plugins, :catalog}
  @empty %{plugins: %{}, broken: [], index: Search.index([]), fingerprint: nil}
  @bundled_root Path.expand("../../../plugins", __DIR__)

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Reads the plugins folder again. Returns the catalog."
  def reload, do: GenServer.call(__MODULE__, :reload, to_timeout(minute: 1))

  @doc """
  `%{plugins: %{id => manifest}, broken: [{dir, errors}], index:, fingerprint:}`.
  Empty before the registry has started.
  """
  def catalog, do: :persistent_term.get(@key, @empty)

  @doc "The plugins folder: config `:clay, :plugins_dir`."
  def dir, do: Application.fetch_env!(:clay, :plugins_dir)

  @doc "The first-party plugins folder: config `:clay, :bundled_plugins_dir`, else the source tree's."
  def bundled_dir, do: Application.get_env(:clay, :bundled_plugins_dir, @bundled_root)

  @impl GenServer
  def init(_opts) do
    Stale.init_cache()
    load()
    {:ok, %{}}
  end

  @impl GenServer
  def handle_call(:reload, _from, state), do: {:reply, load(), state}

  defp load do
    {valid, broken} =
      dir()
      |> Path.join("*/manifest.json")
      |> Path.wildcard()
      |> Enum.map(&Path.dirname/1)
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
