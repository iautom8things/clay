defmodule ClayWeb.GalleryPages do
  @moduledoc "Build-time Kiln pages for the public, static seed gallery."
  use ClayWeb, :html

  @external_resource "priv/gallery/sessions.json"
  @sessions "priv/gallery/sessions.json" |> File.read!() |> Jason.decode!()

  def sessions, do: @sessions

  def pages do
    [
      {"index.html", gallery(%{__changed__: nil})},
      {"fit-coupon/index.html", coupon(%{__changed__: nil})}
    ] ++
      Enum.map(@sessions, fn session ->
        {"#{session["slug"]}/index.html", replay(%{__changed__: nil, session: session})}
      end)
  end

  def static_html(rendered) do
    rendered
    |> Phoenix.HTML.Safe.to_iodata()
    |> IO.iodata_to_binary()
    |> then(&Regex.replace(~r/<!--.*?-->/s, &1, ""))
    |> then(&Regex.replace(~r/ data-phx-loc="[^"]*"/, &1, ""))
    |> then(&Regex.replace(~r/[ \t]+$/m, &1, ""))
  end

  attr :title, :string, required: true
  slot :inner_block, required: true

  def document(assigns) do
    ~H"""
    <!DOCTYPE html>
    <html lang="en">
      <head>
        <meta charset="utf-8" />
        <meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover" />
        <meta name="csrf-token" content="" />
        <title>{@title} · Clay</title>
        <link rel="stylesheet" href="/assets/css/app.css" />
        <script defer src="/assets/js/app.js">
        </script>
      </head>
      <body>
        <main class="min-h-dvh bg-canvas text-label">
          <div class="mx-auto max-w-5xl px-gutter py-6 lg:py-8">
            <header class="flex flex-wrap items-center justify-between gap-3 pb-6">
              <a
                href="/gallery"
                aria-label="Clay gallery"
                class="inline-flex items-center gap-2 text-headline font-display"
              >
                <.glyph name="k-clay" class="size-6 text-tint-text" /> Clay
              </a>
              <nav aria-label="Public pages" class="flex gap-2">
                <.button
                  href="/gallery"
                  variant={if @title != "Find your printer's fit", do: "tinted", else: "plain"}
                  aria-current={if @title != "Find your printer's fit", do: "location"}
                  size="sm"
                >
                  Gallery
                </.button>
                <.button
                  href="/fit-coupon"
                  variant={if @title == "Find your printer's fit", do: "tinted", else: "plain"}
                  aria-current={if @title == "Find your printer's fit", do: "page"}
                  size="sm"
                >
                  Fit coupon
                </.button>
              </nav>
            </header>
            {render_slot(@inner_block)}
            <footer class="mt-8 flex flex-wrap items-center justify-between gap-3 border-t border-separator pt-5 text-footnote text-label-2">
              <span>Free to explore. No account needed.</span>
              <.button href="/founders" variant="plain" size="sm">Meet Clay</.button>
            </footer>
          </div>
        </main>
      </body>
    </html>
    """
  end

  def gallery(assigns) do
    assigns = assign(assigns, :sessions, @sessions)

    ~H"""
    <.document title="See how a part takes shape">
      <section aria-labelledby="gallery-title" class="mb-6 flex flex-col gap-3">
        <p class="text-footnote text-tint-text">Parts that fit your stuff</p>
        <h1 id="gallery-title" class="text-large-title">See how a part takes shape.</h1>
        <p class="max-w-2xl text-body text-label-2">
          Follow a workshop idea through a few changes, then download the part and make it yours.
        </p>
        <p id="seed-disclosure" class="text-footnote text-label-2">
          Four seed walkthroughs with example dimensions. Physical print fit has not been verified.
        </p>
      </section>
      <section id="seed-gallery" aria-label="Seed walkthroughs" class="grid gap-5 md:grid-cols-2">
        <.card
          :for={session <- @sessions}
          id={"seed-#{session["slug"]}"}
          variant="on_canvas"
          title={session["title"]}
          meta={session["summary"]}
        >
          <:media>
            <a href={"/gallery/#{session["slug"]}"} aria-label={"Watch #{session["title"]}"}>
              <.thumbnail
                src={"/gallery/#{session["slug"]}/step-3.png"}
                alt={session["title"]}
                aspect="4:3"
              />
            </a>
          </:media>
          <:action>
            <.button
              id={"watch-#{session["slug"]}"}
              href={"/gallery/#{session["slug"]}"}
              variant="tinted"
              icon="hero-play"
            >
              Watch walkthrough
            </.button>
          </:action>
        </.card>
      </section>
      <section aria-labelledby="try-title" class="mt-8 flex flex-col gap-3">
        <h2 id="try-title" class="text-title-2">Start with your printer</h2>
        <p class="text-body text-label-2">
          Try the free fit coupon, or print the Clay mat for true-scale tool photos.
        </p>
        <div>
          <.button id="gallery-fit-coupon" href="/fit-coupon" icon="k-measure">
            Get the coupon and mat
          </.button>
        </div>
      </section>
    </.document>
    """
  end

  def replay(assigns) do
    ~H"""
    <.document title={@session["title"]}>
      <div class="mb-4">
        <.button href="/gallery" variant="plain" icon="hero-chevron-left">All walkthroughs</.button>
      </div>
      <h1 id="replay-title" class="text-title-1">{@session["title"]}</h1>
      <p class="mb-5 mt-2 text-footnote text-label-2">
        Seed walkthrough · Example dimensions · Print fit unverified
      </p>
      <section id="seed-replay" data-replay class="flex flex-col gap-4">
        <div class="replay-stage">
          <img
            :for={{step, i} <- Enum.with_index(@session["steps"])}
            id={"frame-#{i}"}
            data-frame={i}
            hidden={i != 0}
            src={"/gallery/#{@session["slug"]}/step-#{i+1}.png"}
            alt={"#{@session["title"]}: #{step["title"]}"}
            width="960"
            height="720"
          />
          <p id="replay-image-loading" hidden role="status" class="p-5 text-body text-label-2">
            Loading preview…
          </p>
          <p id="replay-image-error" hidden role="alert" class="p-5 text-body">
            The preview couldn't load. Reload this page to try again. Downloads are still available below.
          </p>
        </div>
        <div id="replay-controls" hidden class="flex items-center justify-between gap-2">
          <.icon_button id="replay-previous" icon="hero-chevron-left" label="Previous step" disabled />
          <.button id="replay-play" variant="filled" aria-pressed="false">Play walkthrough</.button>
          <.icon_button id="replay-next" icon="hero-chevron-right" label="Next step" />
        </div>
        <p
          id="replay-progress"
          role="status"
          aria-live="polite"
          class="text-center text-footnote text-label-2"
        >
          Step 1 of 3
        </p>
        <noscript>
          <p class="text-body text-label-2">
            JavaScript is off. All steps and downloads are shown below.
          </p>
        </noscript>
        <div class="grid gap-3 lg:grid-cols-2">
          <div
            :for={{step, i} <- Enum.with_index(@session["steps"])}
            data-step={i}
            class="replay-copy flex flex-col gap-3"
          >
            <h2 class="text-title-3">{step["title"]}</h2>
            <p class="rounded-card bg-tint-soft p-4 text-body text-on-tint-soft">{step["user"]}</p>
            <p class="text-body text-label-2">{step["assistant"]}</p>
          </div>
        </div>
      </section>
      <section aria-labelledby="download-title" class="mt-6 flex flex-col gap-3">
        <h2 id="download-title" class="text-title-2">Make it yours</h2>
        <p class="text-body text-label-2">
          Check dimensions in your slicer. Print a small test before relying on the fit.
        </p>
        <div class="flex flex-wrap gap-2">
          <.button
            id="download-stl"
            href={"/gallery/#{@session["slug"]}/part.stl"}
            download
            icon="hero-arrow-down-tray"
          >
            Download STL
          </.button>
          <.button
            id="download-source"
            href={"/gallery/#{@session["slug"]}/part.scad"}
            download
            variant="plain"
          >
            Editable source
          </.button>
        </div>
      </section>
    </.document>
    """
  end

  def coupon(assigns) do
    ~H"""
    <.document title="Find your printer's fit">
      <section class="flex flex-col gap-3" aria-labelledby="coupon-title">
        <p class="text-footnote text-tint-text">A small print before a big one</p>
        <h1 id="coupon-title" class="text-large-title">Find your printer's fit.</h1>
        <p class="max-w-2xl text-body text-label-2">
          Print a 6 mm peg and a row of labeled holes. Try the peg in each hole to find the clearance that works for your printer and material.
        </p>
      </section>
      <div class="my-6 grid gap-5 md:grid-cols-2">
        <.card
          id="coupon-holes"
          variant="on_canvas"
          title="Labeled holes"
          meta="0 to 0.40 mm clearance per side"
        >
          <:media>
            <.thumbnail
              src="/gallery/fit-coupon/holes.png"
              alt="A labeled plate of upright holes and horizontal teardrop holes"
              aspect="4:3"
            />
          </:media>
          <:action>
            <.button
              id="coupon-holes-download"
              href="/gallery/fit-coupon/holes.stl"
              download
              icon="hero-arrow-down-tray"
            >
              Download holes
            </.button>
          </:action>
          <:action>
            <.button href="/gallery/fit-coupon/holes.scad" download variant="plain">
              Editable source
            </.button>
          </:action>
        </.card>
        <.card
          id="coupon-peg"
          variant="on_canvas"
          title="6 mm test peg"
          meta="Print both parts with the same settings"
        >
          <:media>
            <.thumbnail
              src="/gallery/fit-coupon/peg.png"
              alt="A 6 mm peg on a flat handle"
              aspect="4:3"
            />
          </:media>
          <:action>
            <.button
              id="coupon-peg-download"
              href="/gallery/fit-coupon/peg.stl"
              download
              icon="hero-arrow-down-tray"
            >
              Download peg
            </.button>
          </:action>
          <:action>
            <.button href="/gallery/fit-coupon/peg.scad" download variant="plain">
              Editable source
            </.button>
          </:action>
        </.card>
      </div>
      <section aria-labelledby="coupon-how-title" class="flex flex-col gap-3">
        <h2 id="coupon-how-title" class="text-title-2">Read the fit</h2>
        <ol class="list-decimal space-y-3 pl-6 text-body text-label-2">
          <li>
            Print both parts at 100% scale in the material you plan to use. Keep their flat bases on the bed.
          </li>
          <li>Try the peg in each upright hole, then the holes through the wall. Don't force it.</li>
          <li>
            Note the smallest label that slides freely, along with your printer, material and print settings. The label is clearance per side, so a 0.20 label adds 0.40 mm to the hole diameter.
          </li>
        </ol>
        <p class="text-footnote text-label-2">
          This checks peg-and-hole fit. Snap latches need their own test coupon.
        </p>
      </section>
      <section id="clay-mat" aria-labelledby="mat-title" class="mt-8 flex flex-col gap-3">
        <h2 id="mat-title" class="text-title-2">The Clay mat</h2>
        <p class="text-body text-label-2">
          Print at 100%, with page scaling off. Measure the 100 mm bar before use. Lay tools flat inside the markers, leave space between them, and photograph the whole page from straight above at 2x zoom, about 50 cm away.
        </p>
        <div class="flex flex-wrap gap-2">
          <.button
            id="mat-letter"
            href="/gallery/fit-coupon/clay-mat-letter.pdf"
            download
            icon="hero-arrow-down-tray"
          >
            Letter PDF
          </.button>
          <.button id="mat-a4" href="/gallery/fit-coupon/clay-mat-a4.pdf" download>A4 PDF</.button>
        </div>
      </section>
    </.document>
    """
  end
end
