defmodule ClayWeb.FilamentComponents do
  @moduledoc """
  The filament page: the colour picker the Colors panel pushes inside its
  sheet (DESIGN.md 7.7). It reads the Bambu catalog (`Clay.Filaments`)
  itself; the caller keeps the state (`current`, `tab`, `query`) and names
  every event, so the page works for any tool that picks a filament.
  """
  use ClayWeb, :html

  @doc """
  A page with a back button to the panel that opened it.

  * The top shows the current colour: a big swatch, its hex (typed into,
    it sends `hex` with the form field `hex`) and its name: the catalog's
    ("PLA Basic Beige"), else `current["name"]`, else "Custom color". Under
    it, `suggested` (the three nearest catalog colours by default).
  * `tab` "filament": a search (`search`, form field `q`), "Used in this
    project", then one swatch grid per line, filtered by `query`.
  * `tab` "custom": a `color_well` (it sends `hex` too), the part's own
    `material`, and "Use this color".
  * Every swatch and "Use this color" send `pick` with `phx-value-color`,
    `phx-value-material` and `phx-value-name`. The tabs send `tab_event`
    with `phx-value-tab`.

  Events are event names or `JS`. Ids derive from `id`: `<id>-back`,
  `<id>-hex`, `<id>-tab-filament`, `<id>-tab-custom`, `<id>-search`,
  `<id>-swatch-<material>-<hex>` (catalog), `<id>-used-<material>-<hex>`,
  `<id>-suggested-<material>-<hex>`, `<id>-well`, `<id>-use`, `<id>-empty`
  (the hex without its `#`).

  ## Examples

      <.filament_page
        id="colors-filament"
        current={%{"color" => "#f7e6de", "material" => "pla", "name" => "PLA Basic Beige"}}
        material="pla"
        tab={@coloring.tab}
        query={@coloring.query}
        used={@coloring.palette}
        back="color_page"
        pick="color_pick"
        tab_event="color_tab"
        search="color_search"
        hex="color_hex"
      />
  """
  attr :id, :string, required: true
  attr :current, :map, required: true, doc: ~s(%{"color", "material", "name"})
  attr :material, :string, default: nil, doc: "the part's own material, for Custom"
  attr :tab, :string, default: "filament", values: ~w(filament custom)
  attr :query, :string, default: ""
  attr :used, :list, default: [], doc: ~s(colours in this project: %{"color", "material", "name"})
  attr :suggested, :list, default: nil, doc: "same shape; nil: the 3 nearest catalog colours"
  attr :back, :any, required: true
  attr :pick, :any, required: true
  attr :tab_event, :any, required: true
  attr :search, :any, required: true
  attr :hex, :any, required: true
  attr :class, :any, default: nil

  def filament_page(assigns) do
    %{current: current, query: query} = assigns
    color = String.downcase(current["color"] || "#ffffff")
    material = current["material"] || assigns.material
    query = String.trim(query || "")

    used =
      assigns.used
      |> Enum.filter(&match?(%{"color" => "#" <> _}, &1))
      |> Enum.map(&with_name/1)
      |> Enum.uniq_by(&key/1)

    lines =
      for line <- Clay.Filaments.lines(),
          colors = Enum.filter(line["colors"], &found?(&1, query)),
          colors != [],
          do: %{line | "colors" => Enum.map(colors, &with_name/1)}

    assigns =
      assign(assigns,
        color: color,
        name: name(material, color, current["name"]),
        own: assigns.material || material,
        current: %{"color" => color, "material" => material},
        suggested:
          Enum.map(assigns.suggested || Clay.Filaments.nearest(color, n: 3), &with_name/1),
        found: Enum.filter(used, &found?(&1, query)),
        used: used,
        lines: lines,
        query: query
      )

    ~H"""
    <div id={@id} class={["k-on-surface flex-1 min-h-0 flex flex-col", @class]}>
      <.nav_bar title="Choose a color" class="shrink-0">
        <:leading>
          <.button
            id={"#{@id}-back"}
            variant="plain"
            icon="hero-chevron-left-mini"
            class="-ml-1 px-1"
            phx-click={@back}
          >
            Colors
          </.button>
        </:leading>
      </.nav_bar>

      <div class="flex-1 min-h-0 overflow-y-auto overscroll-contain px-gutter pt-1 pb-6 space-y-5">
        <%!-- What it is now: swatch, hex and name, then the nearest filaments. --%>
        <div class="grid grid-cols-[3.5rem_minmax(0,1fr)] items-center gap-x-3 gap-y-1">
          <span
            id={"#{@id}-face"}
            class="row-span-2 size-14 rounded-tile bg-(--swatch) inset-ring inset-ring-separator"
            style={"--swatch: #{@color}"}
            aria-hidden="true"
          >
          </span>
          <.form for={%{}} id={"#{@id}-hex-form"} phx-change={@hex} phx-submit={@hex}>
            <.text_field
              id={"#{@id}-hex"}
              name="hex"
              value={String.upcase(@color)}
              label="Hex color"
              maxlength="7"
              autocomplete="off"
              autocapitalize="characters"
              autocorrect="off"
              spellcheck="false"
              enterkeyhint="done"
              phx-debounce="300"
            />
          </.form>
          <p id={"#{@id}-name"} class="text-footnote text-label-2 k-trunc">{@name}</p>
        </div>

        <section :if={@suggested != []} class="space-y-2" aria-labelledby={"#{@id}-suggested"}>
          <h3 id={"#{@id}-suggested"} class="text-footnote text-label-2">Suggested filaments</h3>
          <div class="flex gap-2 overflow-x-auto no-scrollbar -mx-gutter px-gutter">
            <.chip
              :for={c <- @suggested}
              id={"#{@id}-suggested-#{key(c)}"}
              variant="filter"
              dot={c["color"]}
              selected={same?(c, @current)}
              phx-click={@pick}
              phx-value-color={c["color"]}
              phx-value-material={c["material"]}
              phx-value-name={c["name"]}
            >
              {c["name"]}
            </.chip>
          </div>
        </section>

        <.segmented
          tabs
          label="Where the color comes from"
          value={@tab}
          event={@tab_event}
          param="tab"
          options={[
            %{
              value: "filament",
              label: "Filament",
              id: "#{@id}-tab-filament",
              controls: "#{@id}-filament"
            },
            %{value: "custom", label: "Custom", id: "#{@id}-tab-custom", controls: "#{@id}-custom"}
          ]}
        />

        <div
          :if={@tab == "filament"}
          id={"#{@id}-filament"}
          role="tabpanel"
          aria-labelledby={"#{@id}-tab-filament"}
          class="space-y-5"
        >
          <.form for={%{}} id={"#{@id}-search-form"} phx-change={@search} phx-submit={@search}>
            <.text_field
              id={"#{@id}-search"}
              name="q"
              value={@query}
              variant="search"
              label="Search filaments"
              placeholder="Search filaments"
              autocomplete="off"
              enterkeyhint="search"
              phx-debounce="150"
            />
          </.form>
          <.swatches
            :if={@found != []}
            id={"#{@id}-used"}
            title="Used in this project"
            colors={@found}
            current={@current}
            pick={@pick}
          />
          <.swatches
            :for={line <- @lines}
            id={"#{@id}-swatch"}
            title={line["line"]}
            colors={line["colors"]}
            current={@current}
            pick={@pick}
          />
          <p
            :if={@found == [] && @lines == []}
            id={"#{@id}-empty"}
            class="py-6 text-center text-subhead text-label-2"
          >
            No filaments match “{@query}”
          </p>
        </div>

        <div
          :if={@tab == "custom"}
          id={"#{@id}-custom"}
          role="tabpanel"
          aria-labelledby={"#{@id}-tab-custom"}
          class="space-y-5"
        >
          <.form for={%{}} id={"#{@id}-custom-form"} phx-change={@hex}>
            <.group footer="A custom color prints in the part's own material.">
              <.list_row title="Color" subtitle={String.upcase(@color)}>
                <:trailing>
                  <.color_well
                    id={"#{@id}-well"}
                    name="hex"
                    value={@color}
                    label="Custom color"
                    phx-debounce="150"
                  />
                </:trailing>
              </.list_row>
              <.list_row title="Material">
                <:trailing>{line_name(@own)}</:trailing>
              </.list_row>
            </.group>
          </.form>
          <.button
            id={"#{@id}-use"}
            variant="filled"
            size="lg"
            block
            phx-click={@pick}
            phx-value-color={@color}
            phx-value-material={@own}
            phx-value-name={name(@own, @color, nil)}
          >
            Use this color
          </.button>
          <.swatches
            :if={@used != []}
            id={"#{@id}-used"}
            title="Used in this project"
            colors={@used}
            current={@current}
            pick={@pick}
          />
        </div>
      </div>
    </div>
    """
  end

  attr :id, :string, required: true, doc: "the prefix of each swatch's id"
  attr :title, :string, required: true
  attr :colors, :list, required: true
  attr :current, :map, required: true
  attr :pick, :any, required: true

  # A titled grid of swatches: 6 across on a phone, 8 on a desktop. The picked one has a tint
  # ring and its name beside the title, since a phone shows no tooltips.
  defp swatches(assigns) do
    assigns = assign(assigns, :picked, Enum.find(assigns.colors, &same?(&1, assigns.current)))

    ~H"""
    <section class="space-y-2" aria-label={@title}>
      <div class="flex items-baseline justify-between gap-3">
        <h3 class="text-footnote font-semibold text-label-2">{@title}</h3>
        <span :if={@picked} class="text-footnote text-label k-trunc">{@picked["short"]}</span>
      </div>
      <div class="grid grid-cols-6 lg:grid-cols-8 gap-2">
        <button
          :for={c <- @colors}
          type="button"
          id={"#{@id}-#{key(c)}"}
          class={[
            "relative aspect-square w-full rounded-tile bg-(--swatch) inset-ring inset-ring-separator cursor-pointer",
            "transition-transform duration-(--k-dur-fast) ease-snappy active:scale-(--k-press-scale)",
            "aria-pressed:ring-2 aria-pressed:ring-tint aria-pressed:ring-offset-2 aria-pressed:ring-offset-surface",
            "focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-tint",
            "after:absolute after:-inset-1 after:content-['']"
          ]}
          style={"--swatch: #{c["color"]}"}
          aria-label={c["name"]}
          aria-pressed={to_string(same?(c, @current))}
          title={c["short"]}
          phx-click={@pick}
          phx-value-color={c["color"]}
          phx-value-material={c["material"]}
          phx-value-name={c["name"]}
        >
        </button>
      </div>
    </section>
    """
  end

  # "PLA Basic Beige" for the name a pick sends, "Beige" for the tooltip. Catalog colours carry
  # their line; a project colour keeps the name it came with.
  defp with_name(%{"line" => line, "name" => name} = c) do
    Map.merge(c, %{"name" => "#{line} #{name}", "short" => name, "color" => down(c["color"])})
  end

  defp with_name(c) do
    color = down(c["color"])
    full = name(c["material"], color, c["name"])
    Map.merge(c, %{"name" => full, "short" => full, "color" => color})
  end

  defp name(material, color, fallback) do
    case material && Clay.Filaments.find(material, color) do
      %{"line" => line, "name" => name} -> "#{line} #{name}"
      _ -> fallback || "Custom color"
    end
  end

  defp line_name(material) do
    fallback = material && material |> String.replace("_", " ") |> String.upcase()
    Enum.find_value(Clay.Filaments.lines(), fallback, &(&1["material"] == material && &1["line"]))
  end

  # Every word of the query appears in the line, the name or the hex: "matte blue", "#f7e".
  defp found?(_color, ""), do: true

  defp found?(c, query) do
    hay = String.downcase("#{c["line"] || line_name(c["material"])} #{c["name"]} #{c["color"]}")
    query |> String.downcase() |> String.split() |> Enum.all?(&String.contains?(hay, &1))
  end

  defp same?(a, b), do: a["material"] == b["material"] and down(a["color"]) == b["color"]

  defp key(c), do: "#{c["material"]}-#{c["color"] |> down() |> String.trim_leading("#")}"

  defp down(nil), do: nil
  defp down(hex), do: String.downcase(hex)
end
