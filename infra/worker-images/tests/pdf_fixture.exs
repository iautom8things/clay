alias Clay.Guide.Page

unless Page.chrome() == System.fetch_env!("CLAY_CHROME"),
  do: raise("release did not select the packaged Chromium wrapper")

out = "/work/pdf-exports"
File.mkdir_p!(out)
html = Path.join(out, "guide.html")
File.write!(html, "<!doctype html><html><body><h1>Clay guide</h1><p>Assembly.</p></body></html>")
guide_pdf = Path.join(out, "guide.pdf")
{:ok, ^guide_pdf} = Page.pdf(html, guide_pdf)

project = %Clay.Project{slug: "pdf-probe", dir: out, title: "PDF probe"}
source = %{"vendor" => "amazon", "url" => "https://example.invalid/bolts"}

lines = [
  %{
    "count" => 2,
    "title" => "M3 bolt",
    "buy" => "M3 x 10 mm bolt",
    "objects" => ["base"],
    "sources" => [source],
    "buy_from" => source
  }
]

bom_pdf = Clay.Export.Bom.pdf_path(project, out)
^bom_pdf = Clay.Export.Bom.write(project, lines, out)

for pdf <- [guide_pdf, bom_pdf] do
  <<"%PDF", _::binary>> = File.read!(pdf)
  unless Page.page_count(pdf) > 0, do: raise("PDF has no pages: #{pdf}")
  IO.puts("#{Path.basename(pdf)}: #{File.stat!(pdf).size} bytes, #{Page.page_count(pdf)} pages")
end

unless Enum.sort(File.ls!(out)) ==
         Enum.sort(["guide.html", "guide.pdf", "bom.md", "bom.json", "pdf-probe_bom.pdf"]),
       do: raise("PDF exports left temporary files")

if Enum.any?(File.ls!(System.tmp_dir!()), &String.starts_with?(&1, "clay-chrome-")),
  do: raise("PDF exports left Chromium profiles")

IO.puts("guide and BOM PDFs verified")
