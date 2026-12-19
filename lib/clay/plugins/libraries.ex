defmodule Clay.Plugins.Libraries do
  @moduledoc """
  Library plugins on OpenSCAD's include path (docs/PLUGINS.md 4.9). Clay sets
  `OPENSCADPATH` in its own environment, so every OpenSCAD it starts (renders,
  `clay-py look`, plugins, the agent's shell) finds `include <BOSL2/std.scad>`.
  """

  @base {Clay.Plugins, :base_openscadpath}

  @doc "The library folders of `manifests`, absolute, in id order."
  @spec paths([map()]) :: [Path.t()]
  def paths(manifests) do
    for m <- Enum.sort_by(manifests, & &1["id"]),
        m["kind"] == "library",
        p <- m["library"]["paths"],
        do: Path.join(m["dir"], p)
  end

  @doc """
  `OPENSCADPATH` with the library folders after whatever was set before Clay
  first changed it.
  """
  @spec openscad_path([map()]) :: String.t()
  def openscad_path(manifests) do
    [base() | paths(manifests)]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join(":")
  end

  @doc "Sets `OPENSCADPATH` in Clay's environment."
  def put_env(manifests) do
    case openscad_path(manifests) do
      "" -> System.delete_env("OPENSCADPATH")
      path -> System.put_env("OPENSCADPATH", path)
    end
  end

  defp base do
    case :persistent_term.get(@base, :unset) do
      :unset ->
        value = System.get_env("OPENSCADPATH")
        :persistent_term.put(@base, value)
        value

      value ->
        value
    end
  end

  @doc """
  The sha256 of every library plugin's id and version: in a scad job's cache
  key, so bumping a vendored library re-renders what uses it.
  """
  @spec fingerprint([map()]) :: String.t()
  def fingerprint(manifests) do
    manifests
    |> Enum.filter(&(&1["kind"] == "library"))
    |> Enum.map(&{&1["id"], &1["version"]})
    |> Enum.sort()
    |> :erlang.term_to_binary()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end
end
