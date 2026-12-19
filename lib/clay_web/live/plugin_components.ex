defmodule ClayWeb.PluginComponents do
  @moduledoc """
  Plugins in the app (docs/PLUGINS.md 6): the Plugins sheet (this project's
  runs, the plugins available, the broken ones) with a run's detail, and the
  line a derived object's row shows in the Objects tab. The card a finished
  run leaves in the chat is `ClayWeb.Chat.Cards.plugin_card/1`. There are no parameter forms: the chat is the interface,
  so an example chip goes to the composer. Every event goes to
  `ClayWeb.ProjectLive`.
  """

  use ClayWeb, :html

  alias Clay.Project
  alias Clay.Plugins.Run
  alias ClayWeb.ChatOnly
  alias ClayWeb.Project.SheetBar

  import ClayWeb.HistoryComponents, only: [ago: 2]

  @category_titles %{
    "surface" => "Surface",
    "fit" => "Fit and size",
    "mesh" => "Meshes and scans",
    "organize" => "Organize",
    "print" => "Print",
    "import" => "Import",
    "library" => "OpenSCAD libraries"
  }
  @categories ~w(surface fit mesh organize print import library)

  ## The Plugins sheet (6.3)

  attr :loading, :boolean, default: false
  attr :failed, :boolean, default: false
  attr :show, :boolean, default: false, doc: "whether the sheet is open"
  attr :project, :any, required: true
  attr :runs, :list, required: true, doc: "Clay.Plugins.runs/1"
  attr :plugins, :list, required: true, doc: "Clay.Plugins.list/0"
  attr :broken, :list, required: true, doc: "Clay.Plugins.broken/0"
  attr :scene, :any, required: true, doc: "the scene, to tell current and stale runs"
  attr :stale, :map, required: true, doc: "Clay.Plugins.stale/2"
  attr :revisions, :any, required: true, doc: "MapSet of revision numbers still in history"
  attr :pick, :string, default: nil, doc: "the run shown in detail"
  attr :confirm, :boolean, default: false
  attr :running, :any, default: nil, doc: "Clay.Plugins.running/1, or nil or false"
  attr :now, :any, required: true

  @doc """
  The Plugins sheet, a launcher: each plugin is one row that either opens its
  own panel (Texture, Colors) or puts a ready request in the composer. This project's
  runs come first when there are some; a run's detail pushes inside the sheet.
  """
  def plugins_sheet(assigns) do
    run = assigns.pick && Enum.find(assigns.runs, &(&1["id"] == assigns.pick))

    assigns =
      assign(assigns,
        run: run,
        current: current_runs(assigns.scene),
        groups: groups(assigns.plugins),
        names: Map.new(assigns.scene.objects, &{&1.id, &1.name})
      )

    ~H"""
    <.sheet
      id="plugins-sheet"
      show={@show}
      title="Plugins"
      detents={[:medium, :large]}
      on_close={SheetBar.on_close()}
    >
      <:header>
        <SheetBar.sheet_bar
          sheet="plugins-sheet"
          title={if @run, do: @run["title"], else: "Plugins"}
          back={@run && JS.push("plugin_pick", value: %{run: ""})}
          back_label="Plugins"
        />
      </:header>
      <.notice
        :if={@show and @failed}
        id="plugins-load-failed"
        tone="fail"
        title="Could not load Plugins"
      >
        Close this sheet and try again.
      </.notice>
      <div :if={@show and !@loading and !@failed} class="space-y-6 pt-1">
        <.run_detail
          :if={@run}
          run={@run}
          project={@project}
          current={@current}
          stale={@stale}
          revisions={@revisions}
          confirm={@confirm}
          busy={@running not in [nil, false]}
          now={@now}
          names={@names}
        />
        <.group :if={!@run and @runs != []} id="plugin-runs" header="In this project">
          <.list_row
            :for={run <- @runs}
            id={"plugin-run-#{run["id"]}"}
            title={run["title"] <> run_on(run, @names)}
            subtitle={run_subtitle(run, @now)}
            chevron
            phx-click="plugin_pick"
            phx-value-run={run["id"]}
          >
            <:leading><.preview project={@project} run={run} /></:leading>
            <:trailing><.run_badge run={run} current={@current} stale={@stale} /></:trailing>
          </.list_row>
        </.group>
        <div :if={!@run} id="plugins-available" class="space-y-6">
          <.empty_state :if={@groups == []} icon="hero-puzzle-piece" title="No plugins installed" />
          <.group :for={{category, plugins} <- @groups} header={category}>
            <.list_row
              :for={m <- plugins}
              id={"plugin-#{m["id"]}"}
              icon={plugin_glyph(m)}
              icon_tone={
                if m["id"] in ~w(texture print_extras curve_split), do: "tint", else: "neutral"
              }
              title={plugin_verb(m)}
              subtitle={
                if m["id"] in ~w(texture print_extras curve_split) and !ChatOnly.on?(),
                  do: first_sentence(m["summary"]),
                  else: "Opens in the chat"
              }
              class="k-plugin-row"
              phx-click={launch(m)}
            />
          </.group>
          <.group :if={@broken != []}>
            <.disclosure
              id="plugins-broken"
              icon="hero-exclamation-triangle"
              title={"#{length(@broken)} broken #{if length(@broken) == 1, do: "plugin", else: "plugins"}"}
              subtitle="They didn't load; the details are for whoever wrote them"
            >
              <div :for={{dir, errors} <- @broken} class="space-y-1 pb-2">
                <p class="font-mono text-footnote font-semibold">{Path.basename(dir)}</p>
                <p :for={e <- errors} class="font-mono text-footnote text-label-2 break-words">{e}</p>
              </div>
            </.disclosure>
          </.group>
          <p class="text-footnote text-label-2 px-1">
            Or just ask in the chat: {ChatOnly.agent_name()} picks the plugin and its settings.
          </p>
        </div>
      </div>
    </.sheet>
    """
  end

  # Texture has its own panel, except hosted, where edits go through the chat; every other
  # plugin is a request in the composer to edit and send.
  defp launch(%{"id" => "texture"} = m) do
    if ChatOnly.on?(),
      do: launch(Map.delete(m, "id")),
      else: JS.push("texture_open") |> SheetBar.close("plugins-sheet")
  end

  # Print extras' paint has its own panel too: Colors, on the selected part. Hosted, its
  # example is one that paints.
  defp launch(%{"id" => "print_extras"} = m) do
    if ChatOnly.on?(),
      do:
        m
        |> Map.delete("id")
        |> Map.update(
          "examples",
          [],
          &Enum.filter(&1, fn e -> get_in(e, ["params", "paint"]) end)
        )
        |> launch(),
      else: JS.push("color_open") |> SheetBar.close("plugins-sheet")
  end

  # Curve split has its own panel too, on the selected part.
  defp launch(%{"id" => "curve_split"} = m) do
    if ChatOnly.on?(),
      do: launch(Map.delete(m, "id")),
      else: JS.push("curve_split_open") |> SheetBar.close("plugins-sheet")
  end

  defp launch(%{"examples" => [%{"say" => say} | _]} = m),
    do:
      JS.push("plugin_example", value: %{say: say, plugin: m["title"]})
      |> hide_sheet("plugins-sheet")

  defp launch(m),
    do:
      JS.push("plugin_example", value: %{say: "Use #{m["title"]}: ", plugin: m["title"]})
      |> hide_sheet("plugins-sheet")

  @verbs %{
    "texture" => "Add a texture",
    "emboss" => "Emboss text or a logo",
    "fit_bed" => "Scale to fit the bed",
    "split" => "Split for the bed",
    "repair" => "Repair the mesh",
    "simplify" => "Simplify the mesh",
    "mirror" => "Mirror a part",
    "thread" => "Add a thread",
    "lithophane" => "Make a lithophane",
    "relief" => "Make an image relief",
    "thickness" => "Check wall thickness",
    "tolerance" => "Print a tolerance test",
    "step_import" => "Import a STEP file",
    "gridfinity_baseplate" => "Make a gridfinity baseplate",
    "gridfinity_label" => "Make gridfinity labels",
    "print_extras" => "Paint colors",
    "curve_split" => "Split off a piece"
  }

  @glyphs %{
    "texture" => "hero-sparkles",
    "emboss" => "hero-pencil",
    "fit_bed" => "hero-arrows-pointing-in",
    "split" => "hero-scissors",
    "repair" => "hero-wrench",
    "simplify" => "hero-funnel",
    "mirror" => "hero-arrows-right-left",
    "thread" => "hero-cog-6-tooth",
    "lithophane" => "hero-light-bulb",
    "relief" => "hero-photo",
    "thickness" => "hero-eye-dropper",
    "tolerance" => "hero-beaker",
    "step_import" => "hero-arrow-down-on-square",
    "gridfinity_baseplate" => "hero-squares-2x2",
    "gridfinity_label" => "hero-tag",
    "print_extras" => "k-bucket",
    "curve_split" => "hero-scissors"
  }

  defp plugin_verb(m), do: @verbs[m["id"]] || m["title"]

  defp plugin_glyph(%{"kind" => "library"}), do: "hero-book-open"
  defp plugin_glyph(m), do: @glyphs[m["id"]] || "hero-puzzle-piece"

  # The summary's first sentence; the rest is for plugin_describe.
  defp first_sentence(nil), do: nil

  defp first_sentence(text) do
    case Regex.run(~r/^.+?[.!?](?=\s|$)/, text) do
      [sentence] -> String.trim_trailing(sentence, ".")
      nil -> text
    end
  end

  defp run_subtitle(run, now) do
    [ago(run["at"], now), param_line(run)]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join(" · ")
    |> upcase_first()
  end

  defp upcase_first(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest
  defp upcase_first(text), do: text

  attr :run, :map, required: true
  attr :project, :any, required: true
  attr :current, :map, required: true
  attr :stale, :map, required: true
  attr :revisions, :any, required: true
  attr :confirm, :boolean, default: false
  attr :busy, :boolean, default: false
  attr :now, :any, required: true
  attr :names, :map, default: %{}

  defp run_detail(assigns) do
    object = assigns.current[assigns.run["id"]]

    assigns =
      assign(assigns,
        object: object,
        stale?: is_binary(object) and Map.has_key?(assigns.stale, object),
        undo?:
          is_integer(assigns.run["before"]) and
            MapSet.member?(assigns.revisions, assigns.run["before"]) and
            assigns.run["revision"] != nil
      )

    ~H"""
    <div id={"plugin-run-detail-#{@run["id"]}"} class="space-y-5">
      <div class="flex items-center gap-4">
        <.preview project={@project} run={@run} big />
        <div class="min-w-0 space-y-1">
          <p class="text-headline">{@run["title"]}{run_on(@run, @names)}</p>
          <p class="text-subhead text-label-2">
            {upcase_first(ago(@run["at"], @now))}<span :if={@run["duration_s"]}> · took {@run["duration_s"]} s</span>
          </p>
          <div class="flex flex-wrap gap-1.5">
            <.run_badge run={@run} current={@current} stale={@stale} />
          </div>
        </div>
      </div>
      <p :if={@run["summary"]} class="text-body px-1">{@run["summary"]}</p>
      <.notice :if={@run["error"]} tone="fail" title="It didn't finish">{@run["error"]}</.notice>
      <.notice :for={w <- @run["warnings"] || []} tone="warn">{w}</.notice>
      <.notice :if={@stale?} tone="warn" title="Out of date">
        What {@object} was made from changed since {@run["title"]} ran.
      </.notice>
      <.group :if={param_chips(@run) != []} header="Settings">
        <.list_row :for={[label, value] <- param_chips(@run)} title={label}>
          <:trailing>{value}</:trailing>
        </.list_row>
      </.group>
      <ChatOnly.hint_notice :if={@stale? or @undo? or @object} id="plugin-chat-only" />
      <ChatOnly.fieldset>
        <div class="space-y-2">
          <.button
            :if={@stale?}
            variant="filled"
            size="lg"
            block
            icon="hero-arrow-path-mini"
            disabled={@busy}
            phx-click="plugin_rerun"
            phx-value-id={@object}
          >
            Re-run {@run["title"]}
          </.button>
          <div :if={@undo? or @object} class="flex gap-2">
            <.button
              :if={@undo?}
              icon="hero-arrow-uturn-left-mini"
              class="flex-1"
              phx-click="undo"
              phx-value-n={@run["before"]}
            >
              Undo
            </.button>
            <.button
              :if={@object}
              id="plugin-revert"
              variant="destructive"
              icon="hero-trash-mini"
              class="flex-1"
              disabled={@busy}
              phx-click="plugin_revert"
              phx-value-id={@object}
            >
              Remove
            </.button>
          </div>
        </div>
      </ChatOnly.fieldset>
      <.group>
        <.disclosure id={"plugin-run-more-#{@run["id"]}"} title="Developer details">
          <p class="font-mono text-footnote text-label-2 break-words">
            {@run["plugin"]} {@run["version"]} · run {@run["id"]}
          </p>
        </.disclosure>
      </.group>
    </div>
    """
  end

  attr :run, :map, required: true
  attr :current, :map, required: true
  attr :stale, :map, required: true

  defp run_badge(assigns) do
    object = assigns.current[assigns.run["id"]]
    assigns = assign(assigns, state: badge_state(assigns.run, object, assigns.stale))

    ~H"""
    <.badge :if={@state == :stale} tone="warn">Stale</.badge>
    <.badge :if={@state == :failed} tone="fail">Failed</.badge>
    <.badge :if={@state == :cancelled}>Cancelled</.badge>
    <.badge :if={@state == :plan}>Plan</.badge>
    <.badge :if={@state == :replaced}>Replaced</.badge>
    """
  end

  defp badge_state(%{"status" => "cancelled"}, _object, _stale), do: :cancelled
  defp badge_state(%{"status" => s}, _object, _stale) when s != "ok", do: :failed
  defp badge_state(%{"mode" => "plan"}, _object, _stale), do: :plan

  defp badge_state(_run, object, stale) when is_binary(object) and is_map_key(stale, object),
    do: :stale

  defp badge_state(%{"placed" => %{"mode" => "derive"}}, nil, _stale), do: :replaced
  defp badge_state(_run, _object, _stale), do: nil

  attr :project, :any, required: true
  attr :run, :map, required: true
  attr :big, :boolean, default: false

  defp preview(assigns) do
    assigns = assign(assigns, url: preview_url(assigns.project, assigns.run))

    ~H"""
    <.thumbnail
      src={@url}
      size={if @big, do: "card", else: "tile"}
      class={if @big, do: "size-28 shrink-0", else: "size-12 shrink-0"}
    >
      <.glyph
        name={if @run["status"] == "ok", do: "hero-sparkles", else: "hero-x-circle"}
        class={["m-auto text-label-3", if(@big, do: "size-10", else: "size-5")]}
      />
    </.thumbnail>
    """
  end

  ## The Objects and Tune tabs (6.4)

  @doc """
  For each derived object, `%{title, plugin, stale}`: what the Objects tab and
  the Tune tab say about it.
  """
  @spec made(Project.t(), Clay.Scene.t()) :: %{String.t() => map()}
  def made(project, %Clay.Scene{objects: objects} = scene) do
    if Enum.any?(objects, & &1.derived) do
      stale = Clay.Plugins.stale(project, scene)

      for %{derived: %{"plugin" => plugin}} = o <- objects, o.role != "source", into: %{} do
        title = (Clay.Plugins.get(plugin) || %{})["title"] || plugin
        {o.id, %{title: title, plugin: plugin, stale: stale[o.id]}}
      end
    else
      %{}
    end
  end

  ## The Tune tab (6.4)

  @doc """
  Tune's scad objects with each plugin source shown as the object made from
  it: its name and colour, since that is what the user knows.
  """
  def tune_sources(scad, objects) do
    scene = %Clay.Scene{objects: objects}

    for o <- scad do
      case o do
        %{role: "source"} ->
          owner = Clay.Scene.owner(scene, o)
          %{o | name: owner.name, color: owner.color}

        _ ->
          o
      end
    end
  end

  # A run's row tells two runs of one plugin apart: "pattern hex · depth 1.2 mm · scale 8 mm".
  defp param_line(run) do
    run
    |> param_chips()
    |> Enum.take(3)
    |> Enum.map_join(" · ", fn [label, value] -> "#{String.downcase(label)} #{value}" end)
  end

  @doc "The object a Tune chip selects: for a plugin's source, the object made from it."
  def tune_owner(objects, id) do
    scene = %Clay.Scene{objects: objects}

    case Clay.Scene.get(scene, id) do
      %{role: "source"} = o -> Clay.Scene.owner(scene, o).id
      _ -> id
    end
  end

  @doc "The object whose sliders Tune shows for `id`: a derived object's root source."
  def tune_target(_objects, nil), do: nil

  def tune_target(objects, id) do
    case Clay.Scene.sources_of(%Clay.Scene{objects: objects}, id) do
      [] -> id
      sources -> List.last(sources).id
    end
  end

  attr :source, :any, required: true, doc: "the object whose sliders are shown"
  attr :objects, :list, required: true
  attr :project, :any, required: true

  @doc ~s(Above a source's sliders: what changing them means, and Re-run once the result is out of date.)
  def tune_note(%{source: %{role: "source"}} = assigns) do
    scene = %Clay.Scene{objects: assigns.objects}
    owner = Clay.Scene.owner(scene, assigns.source)
    made = made(assigns.project, scene)[owner.id]
    assigns = assign(assigns, owner: owner, made: made)

    ~H"""
    <.notice
      :if={@made}
      id="tune-plugin-note"
      tone={if @made.stale, do: "warn", else: "neutral"}
      icon="hero-sparkles-mini"
      title={if @made.stale, do: "#{@owner.name} is out of date"}
    >
      {if @made.stale,
        do: "Run #{@made.title} again to bring it up to date.",
        else: "These shape what #{@made.title} worked on. Change them and run it again."}
      <:action :if={@made.stale}>
        <.button
          size="sm"
          variant="tinted"
          disabled={ChatOnly.on?()}
          phx-click="plugin_rerun"
          phx-value-id={@owner.id}
        >
          Re-run
        </.button>
      </:action>
    </.notice>
    """
  end

  def tune_note(assigns), do: ~H""

  ## Helpers

  @doc "The params a run's detail shows."
  def param_chips(run) do
    case Clay.Plugins.get(run["plugin"]) do
      %{} = m ->
        Run.chips(
          m,
          run["params"] || %{},
          Map.keys(get_in(run, ["args", "params"]) || %{})
        )

      nil ->
        []
    end
  end

  # Run id => the object that run's output still is, for runs whose change is in the scene.
  defp current_runs(%Clay.Scene{objects: objects}) do
    for %{derived: %{"run" => run}, role: role} = o <- objects,
        role != "source",
        reduce: %{} do
      acc -> Map.put_new(acc, run, o.id)
    end
  end

  defp current_runs(_scene), do: %{}

  defp groups(plugins) do
    plugins
    |> Enum.group_by(& &1["category"])
    |> Enum.sort_by(fn {c, _} -> Enum.find_index(@categories, &(&1 == c)) || 99 end)
    # Texture, the one with a panel of its own, leads its group.
    |> Enum.map(fn {c, ms} ->
      {@category_titles[c] || c, Enum.sort_by(ms, &{&1["id"] != "texture", plugin_verb(&1)})}
    end)
  end

  # What a run worked on, by the objects' names (an id only when the object has gone).
  defp run_on(%{"placed" => %{"object" => id}}, names) when is_binary(id),
    do: " · #{name_of(id, names)}"

  defp run_on(%{"placed" => %{"added" => [_ | _] = ids}}, names),
    do: " · #{Enum.map_join(ids, ", ", &name_of(&1, names))}"

  defp run_on(%{"object" => id}, names) when is_binary(id), do: " · #{name_of(id, names)}"
  defp run_on(_run, _names), do: ""

  defp name_of(id, names), do: Map.get(names, id) || id

  defp preview_url(project, run) do
    with rel when is_binary(rel) <- Run.picture(run),
         path = Path.join(project.dir, rel),
         true <- File.regular?(path) do
      Project.url(project, path)
    else
      _ -> nil
    end
  end
end
