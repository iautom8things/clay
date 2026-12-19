defmodule Clay.OpenscadWasm do
  @moduledoc """
  The OpenSCAD WebAssembly build that the Sketch spike renders with in the
  browser. It is an official
  OpenSCAD snapshot, pinned by version and SHA-256 and unpacked into
  `priv/static/vendor/openscad/`, so the page loads it from Clay's own origin
  and never from a CDN. `mix openscad_wasm.fetch` installs it.

  OpenSCAD is GPL-2.0-or-later and the build links GPL-3.0 CGAL, so the binary
  is GPL-3.0. It stays a separate file the page fetches; `source_url/0` is the
  matching source.
  """

  @version "2026.10.05"
  @commit "c0ac8289"
  @sha256 "a27c885251865aca407af68908ced454266f902cd2b59e1923e33a97c825ef3d"
  @files ~w(openscad.js openscad.wasm)

  def version, do: @version
  def url, do: "https://files.openscad.org/snapshots/OpenSCAD-#{@version}-WebAssembly-web.zip"
  def source_url, do: "https://github.com/openscad/openscad/tree/#{@commit}"
  def sha256, do: @sha256

  @doc "Where the build is served from: `/vendor/openscad/` under the app's static files."
  def dir, do: Application.app_dir(:clay, "priv/static/vendor/openscad")

  @doc "Whether both files of the pinned build are in `dir`."
  def installed?(dir \\ dir()) do
    File.read(Path.join(dir, "VERSION")) == {:ok, @version} and
      Enum.all?(@files, &File.regular?(Path.join(dir, &1)))
  end

  @doc """
  Downloads the pinned snapshot and installs it into `dir`. `req_options` go to
  `Req.get/2`.
  """
  def fetch(dir \\ dir(), req_options \\ []) do
    case Req.get(url(), [decode_body: false, retry: false] ++ req_options) do
      {:ok, %Req.Response{status: 200, body: zip}} -> install(zip, dir)
      {:ok, %Req.Response{status: status}} -> {:error, "#{url()} answered #{status}"}
      {:error, exception} -> {:error, Exception.message(exception)}
    end
  end

  @doc """
  Checks `zip` against the pinned SHA-256 (or `sha256`), then writes its
  `openscad.js` and `openscad.wasm` into `dir` with a `VERSION` file.
  Nothing is written unless the checksum matches and both files are there.
  """
  def install(zip, dir, sha256 \\ @sha256) when is_binary(zip) do
    with :ok <- checksum(zip, sha256),
         {:ok, entries} <- unzip(zip) do
      File.mkdir_p!(dir)
      for {name, data} <- entries, do: File.write!(Path.join(dir, name), data)
      File.write!(Path.join(dir, "VERSION"), @version)
      :ok
    end
  end

  defp checksum(zip, expected) do
    case :crypto.hash(:sha256, zip) |> Base.encode16(case: :lower) do
      ^expected -> :ok
      actual -> {:error, "checksum #{actual}, expected #{expected}"}
    end
  end

  defp unzip(zip) do
    case :zip.unzip(zip, [:memory, file_list: Enum.map(@files, &String.to_charlist/1)]) do
      {:ok, entries} when length(entries) == length(@files) ->
        {:ok, Enum.map(entries, fn {name, data} -> {to_string(name), data} end)}

      {:ok, _} ->
        {:error, "the zip lacks #{Enum.join(@files, " or ")}"}

      {:error, reason} ->
        {:error, "not a zip: #{inspect(reason)}"}
    end
  end
end
