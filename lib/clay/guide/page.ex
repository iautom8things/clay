defmodule Clay.Guide.Page do
  @moduledoc """
  The guide as a self-contained web page (`priv/guide/guide.html.eex`: images
  inlined, CSS inline, no scripts) and as a PDF printed from it by headless
  Chrome (config `:clay, :chrome`). docs/ASSEMBLY.md 5.3.
  """

  require EEx
  require Logger

  alias Clay.{Assembly, Guide, Project, Scene}
  alias Clay.Guide.Pictures

  @template Path.expand("../../../priv/guide/guide.html.eex", __DIR__)
  @external_resource @template
  EEx.function_from_file(:defp, :template, @template, [:assigns])

  @chrome "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
  @timeout to_timeout(minute: 2)

  @doc "Chrome's path: config `:clay, :chrome`, else the usual macOS install."
  def chrome, do: Application.get_env(:clay, :chrome) || @chrome

  @doc "True when Chrome is installed where `chrome/0` says."
  def chrome?, do: File.exists?(chrome())

  @doc "Writes the guide page to `out`. Returns `{:ok, out}`."
  @spec html(Project.t(), map(), Scene.t(), [{non_neg_integer(), Path.t()}], Path.t()) ::
          {:ok, Path.t()} | {:error, String.t()}
  def html(%Project{} = project, guide, %Scene{} = scene, pics, out) do
    pics = Map.new(pics)
    File.mkdir_p!(Path.dirname(out))
    tmp = "#{out}.#{System.unique_integer([:positive])}.tmp"
    File.write!(tmp, template(assigns(project, guide, scene, pics)))
    File.rename!(tmp, out)
    {:ok, out}
  end

  @doc "Prints `html` to `out` with headless Chrome. Returns `{:ok, out}`."
  @spec pdf(Path.t(), Path.t()) :: {:ok, Path.t()} | {:error, String.t()}
  def pdf(html, out) do
    if chrome?() do
      profile = profile!()
      tmp = "#{out}.#{System.unique_integer([:positive])}.tmp.pdf"

      args = [
        "--headless=new",
        "--disable-gpu",
        "--no-pdf-header-footer",
        "--no-first-run",
        "--no-default-browser-check",
        "--user-data-dir=#{profile}",
        "--print-to-pdf=#{tmp}",
        "file://" <> URI.encode(Path.expand(html))
      ]

      result = run(chrome(), args)
      File.rm_rf(profile)

      case result do
        {:ok, _log} ->
          if File.regular?(tmp) and File.stat!(tmp).size > 0 do
            File.rename!(tmp, out)
            {:ok, out}
          else
            {:error, "Chrome wrote no PDF"}
          end

        {:error, msg} ->
          File.rm(tmp)
          {:error, "Chrome couldn't print the guide: #{msg}"}
      end
    else
      {:error,
       "Google Chrome isn't installed at #{chrome()}, so there is no PDF (set config :clay, :chrome)."}
    end
  end

  @doc "The PDF's first page as a PNG at `out` (macOS sips), or nil."
  @spec first_page(Path.t(), Path.t()) :: Path.t() | nil
  def first_page(pdf, out) do
    File.mkdir_p!(Path.dirname(out))

    case Clay.Process.cmd("sips", ["-s", "format", "png", "-Z", "1400", pdf, "--out", out],
           stderr_to_stdout: true
         ) do
      {_, 0} -> if File.regular?(out), do: out
      {log, _} -> Logger.warning("sips: #{log}") && nil
    end
  rescue
    _ -> nil
  end

  @doc "Pages in a PDF Chrome wrote."
  @spec page_count(Path.t()) :: non_neg_integer()
  def page_count(pdf) do
    case File.read(pdf) do
      {:ok, body} -> length(Regex.scan(~r|/Type\s*/Page[^s]|, body))
      _ -> 0
    end
  end

  @doc """
  A contact sheet of the step pictures (Chrome screenshot of a grid), for the
  agent. Returns the PNG or nil.
  """
  @spec contact_sheet(map(), [{non_neg_integer(), Path.t()}], Path.t()) :: Path.t() | nil
  def contact_sheet(guide, pics, out) do
    if chrome?() do
      steps = Map.new(guide["steps"], &{&1["n"], &1})
      cols = 4
      rows = div(length(pics) + cols - 1, cols)
      width = 1600
      cell = div(width, cols)
      height = rows * (div(cell * 3, 4) + 34)

      cells =
        Enum.map_join(pics, "", fn {n, png} ->
          caption = if n == 0, do: "All the parts", else: "#{n}. #{steps[n]["title"]}"

          ~s|<figure><img src="#{data_uri(png)}"><figcaption>#{escape(caption)}</figcaption></figure>|
        end)

      html = """
      <!doctype html><meta charset="utf-8"><style>
      body{margin:0;font:13px -apple-system,Helvetica,sans-serif;background:#fff}
      main{display:grid;grid-template-columns:repeat(#{cols},minmax(0,1fr))}
      figure{margin:0;box-shadow:inset 0 0 0 1px #e5e7eb;min-width:0}img{display:block;width:100%;aspect-ratio:4/3}
      figcaption{padding:6px 8px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;height:20px}
      </style><main>#{cells}</main>
      """

      page = Path.rootname(out) <> ".html"
      File.mkdir_p!(Path.dirname(out))
      File.write!(page, html)
      profile = profile!()

      args = [
        "--headless=new",
        "--disable-gpu",
        "--hide-scrollbars",
        "--no-first-run",
        "--user-data-dir=#{profile}",
        "--window-size=#{width},#{height}",
        "--screenshot=#{out}",
        "file://" <> URI.encode(page)
      ]

      result = run(chrome(), args)
      File.rm_rf(profile)
      File.rm(page)
      if match?({:ok, _}, result) and File.regular?(out), do: out
    end
  end

  # Chrome trusts whatever its profile holds, and the temp folder outlives a run: each run
  # makes a folder under a random name, so nothing left there beforehand is ever used.
  defp profile! do
    name = Base.encode16(:crypto.strong_rand_bytes(12), case: :lower)
    path = Path.join(System.tmp_dir!(), "clay-chrome-" <> name)
    :ok = File.mkdir(path)
    path
  end

  # Chrome's headless shell on macOS often keeps running after it has written
  # its file, so the run ends when Chrome says it wrote it, and Chrome is
  # stopped then.
  defp run(exe, args) do
    port = Clay.Process.open(exe, args, line: 8192, timeout: @timeout)
    deadline = System.monotonic_time(:millisecond) + @timeout
    result = wait(port, deadline, [])
    if result != :exited, do: Clay.Process.stop(port)

    case result do
      {:written, log} ->
        {:ok, log}

      {:failed, status, log} ->
        {:error, "exit #{status}: #{log |> Enum.take(-6) |> Enum.join("\n")}"}

      :timeout ->
        {:error, "timed out"}

      :exited ->
        {:ok, ""}
    end
  end

  defp wait(port, deadline, log) do
    left = max(deadline - System.monotonic_time(:millisecond), 0)

    if left == 0 do
      :timeout
    else
      receive do
        {^port, {:data, {_, line}}} ->
          if line =~ ~r/bytes written to file|Written to file/,
            do: {:written, Enum.reverse([line | log])},
            else: wait(port, deadline, Enum.take([line | log], 200))

        {^port, {:exit_status, 0}} ->
          :exited

        {^port, {:exit_status, status}} ->
          {:failed, status, Enum.reverse(log)}
      after
        left -> :timeout
      end
    end
  end

  ## What the template gets

  defp assigns(project, guide, scene, pics) do
    manifest = Assembly.manifest(project) || %{"objects" => []}
    rows = Map.new(manifest["objects"], &{&1["id"], &1})
    bom = Guide.bom(project)
    export = export_report(project)

    steps =
      for s <- guide["steps"] do
        %{
          n: s["n"],
          title: s["title"],
          kind: s["kind"],
          notes: s["notes"],
          image: pics[s["n"]] && data_uri(pics[s["n"]]),
          hardware: Guide.chips(s),
          tools: s["tools"] || []
        }
      end

    parts =
      for o <- scene.objects,
          o.role == "part",
          get_in(Map.get(o, :print) || %{}, ["test"]) != true do
        size = get_in(rows, [o.id, "bbox", "size"])

        %{
          name: o.name || o.id,
          color: o.color,
          size: size && Enum.map_join(size, " × ", &round/1)
        }
      end

    pieces =
      bom
      |> Enum.reject(&(&1["kind"] == "consumable"))
      |> Enum.map(&(&1["count"] || 0))
      |> Enum.sum()

    tools =
      (Enum.map(bom, & &1["tool"]) ++ Enum.flat_map(guide["steps"], &(&1["tools"] || [])))
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> Clay.Guide.Steps.distinct_tools()

    %{
      title: guide["title"],
      intro: guide["intro"],
      overview: pics[0] && data_uri(pics[0]),
      steps: steps,
      pairs: Enum.chunk_every(steps, 2),
      parts: parts,
      plates: plates(project, export),
      totals: export && totals(export),
      bom: bom,
      pieces: pieces,
      tools: tools,
      date: Date.utc_today() |> Calendar.strftime("%-d %B %Y")
    }
  end

  # export/report.json when it describes the current design.
  defp export_report(project) do
    case Clay.Export.last(project) do
      %{"stale" => true} -> nil
      %{"plates" => [_ | _]} = r -> r
      _ -> nil
    end
  end

  defp plates(_project, nil), do: []

  defp plates(project, report) do
    for p <- report["plates"] || [] do
      image = p["image"] && Path.join(project.dir, p["image"])

      %{
        n: p["n"],
        name: p["name"],
        objects: Enum.map(p["objects"] || [], &(&1["name"] || &1["id"])),
        time: duration(p["time_s"]),
        grams: p["grams"] && "#{round(p["grams"])} g",
        image: image && File.regular?(image) && data_uri(image)
      }
    end
  end

  defp totals(report) do
    plates = length(report["plates"] || [])

    [
      "#{plates} #{if plates == 1, do: "plate", else: "plates"}",
      duration(report["total_time_s"]),
      report["total_grams"] && "#{round(report["total_grams"])} g of filament",
      report["printer"]
    ]
    |> Enum.filter(& &1)
    |> Enum.join(" · ")
  end

  @doc "`\"6 h 27 min\"` for seconds."
  def duration(nil), do: nil

  def duration(s) when is_number(s) do
    m = round(s / 60)

    case {div(m, 60), rem(m, 60)} do
      {0, m} -> "#{m} min"
      {h, 0} -> "#{h} h"
      {h, m} -> "#{h} h #{String.pad_leading(Integer.to_string(m), 2, "0")} min"
    end
  end

  defp data_uri(path) do
    case File.read(path) do
      {:ok, body} -> "data:image/png;base64," <> Base.encode64(body)
      _ -> nil
    end
  end

  @doc false
  def escape(nil), do: ""

  def escape(text),
    do: text |> to_string() |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()

  @doc false
  def pad(n), do: Pictures.pad(n)
end
