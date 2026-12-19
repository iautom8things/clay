defmodule Clay.Export.Bom do
  @moduledoc """
  The export's hardware files (docs/ASSEMBLY.md 4.4): `bom.md` (the list
  with a buy link and pack count per line), `bom.json` (the same lines as
  data, sources included) and `<stem>_bom.pdf` (printed by headless Chrome,
  for the 3MF's Auxiliaries/Bill of Materials). The lines are
  `Clay.Hardware.bom/1`'s.
  """

  alias Clay.Project
  alias Clay.Guide.Page
  alias Clay.Hardware.Sources

  @doc "`export/<stem>_bom.pdf` (`Clay.Project.stem/1`)."
  @spec pdf_path(Project.t(), Path.t()) :: Path.t()
  def pdf_path(%Project{} = project, out), do: Path.join(out, "#{Project.stem(project)}_bom.pdf")

  @doc """
  Writes `bom.md` and `bom.json` into `out`, and the PDF when there is
  hardware to buy and Chrome prints it. Returns the PDF's path or nil.
  """
  @spec write(Project.t(), [map()], Path.t()) :: Path.t() | nil
  def write(%Project{} = project, lines, out) do
    File.write!(Path.join(out, "bom.md"), markdown(project.title, lines))

    File.write!(
      Path.join(out, "bom.json"),
      Jason.encode_to_iodata!(
        %{
          "title" => project.title,
          "outdoor" => Enum.any?(lines, & &1["outdoor"]),
          "lines" => lines
        },
        pretty: true
      )
    )

    pdf = pdf_path(project, out)
    File.rm(pdf)
    if lines != [], do: print(project.title, lines, pdf)
  end

  @doc "The hardware list as Markdown: each line, where to buy it, the notes, then the tools."
  @spec markdown(String.t(), [map()]) :: String.t()
  def markdown(title, []), do: "# #{title}\n\nNo hardware to buy: every piece is printed.\n"

  def markdown(title, lines) do
    items =
      Enum.map(lines, fn line ->
        others =
          for s <- line["sources"], s != line["buy_from"], do: "[#{Sources.name(s)}](#{s["url"]})"

        Enum.join(
          [
            "- **#{line["count"]} × #{line["title"] || line["buy"]}** (#{Enum.join(line["objects"], ", ")})",
            "  - Buy: #{line["buy"]}",
            "  - From: [#{Sources.name(line["buy_from"])}](#{line["buy_from"]["url"]})" <>
              if(text = Sources.packs_text(line), do: ", #{text}", else: ""),
            line["note"] && "  - Note: #{line["note"]}",
            others != [] && "  - Also: #{Enum.join(others, ", ")}"
          ]
          |> Enum.filter(&is_binary/1),
          "\n"
        )
      end)

    Enum.join(
      ["# #{title}", "", "Hardware to buy:", "" | items] ++
        tools(lines) ++ ["", checked(lines)],
      "\n"
    ) <> "\n"
  end

  defp tools(lines) do
    case lines |> Enum.map(& &1["tool"]) |> Enum.reject(&is_nil/1) |> Enum.uniq() do
      [] -> []
      tools -> ["", "Tools: #{Enum.join(tools, ", ")}."]
    end
  end

  defp checked(lines) do
    case lines
         |> Enum.flat_map(& &1["sources"])
         |> Enum.map(& &1["checked"])
         |> Enum.reject(&is_nil/1) do
      [] ->
        "Amazon links are searches built from the buy text."

      dates ->
        "Bambu prices are the US store's on #{Enum.max(dates)}. Amazon links are searches built from the buy text."
    end
  end

  defp print(title, lines, pdf) do
    html = pdf <> ".#{System.unique_integer([:positive])}.html"
    File.write!(html, html(title, lines))

    try do
      case Page.pdf(html, pdf) do
        {:ok, pdf} -> pdf
        {:error, _} -> nil
      end
    after
      File.rm(html)
    end
  end

  defp html(title, lines) do
    rows =
      Enum.map_join(lines, "\n", fn line ->
        source = line["buy_from"]

        """
        <tr><td class="n">#{line["count"]}</td>
        <td><b>#{esc(line["title"] || line["buy"])}</b><br><span class="sub">#{esc(line["buy"])}</span>#{if line["note"], do: ~s(<br><span class="note">#{esc(line["note"])}</span>), else: ""}</td>
        <td><a href="#{esc(source["url"])}">#{esc(Sources.name(source))}</a>#{if t = Sources.packs_text(line), do: "<br>#{esc(t)}", else: ""}</td>
        <td class="sub">#{esc(Enum.join(line["objects"], ", "))}</td></tr>
        """
      end)

    tools = lines |> Enum.map(& &1["tool"]) |> Enum.reject(&is_nil/1) |> Enum.uniq()

    """
    <!doctype html><html><head><meta charset="utf-8"><title>#{esc(title)}: hardware</title>
    <style>
    body { font: 11pt -apple-system, Helvetica, Arial, sans-serif; color: #1c1917; margin: 18mm; }
    h1 { font-size: 18pt; margin: 0 0 4mm; }
    table { border-collapse: collapse; width: 100%; }
    th, td { text-align: left; vertical-align: top; padding: 2.5mm 2mm; border-bottom: 1px solid #e7e5e4; }
    th { font-size: 9pt; text-transform: uppercase; color: #78716c; }
    .n { font-weight: 600; white-space: nowrap; }
    .sub { color: #57534e; font-size: 9pt; }
    .note { color: #b45309; font-size: 9pt; }
    a { color: #0369a1; }
    p { color: #57534e; font-size: 9pt; }
    </style></head><body>
    <h1>Hardware for #{esc(title)}</h1>
    <table><tr><th>Qty</th><th>Item</th><th>Buy from</th><th>For</th></tr>
    #{rows}
    </table>
    #{if tools == [], do: "", else: "<p><b>Tools:</b> #{esc(Enum.join(tools, ", "))}.</p>"}
    <p>#{esc(checked(lines))}</p>
    </body></html>
    """
  end

  defp esc(text),
    do: text |> to_string() |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()
end
