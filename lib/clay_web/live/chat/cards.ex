defmodule ClayWeb.Chat.Cards do
  @moduledoc """
  Result cards in the chat (DESIGN.md 5.7, 6.5): what a turn produced, as a
  Kiln `card/1` with at most two actions.

    * `files_card/1`: print files (or the assembly guide) ready, with the plate
      strip, the three facts, Download and Open Print.
    * `plugin_card/1`: a plugin run, "Textured the stand", before and after,
      Undo and Details. The settings sit under Details in words.
    * `revision_card/1`: the version a turn saved, Show and Undo.
    * `template_card/1`: a template that can make what was asked
      (`Clay.TemplateRouter`), Use the template or Ask Claude instead.
    * `render_error/1`: the model didn't render, in words, with Ask Claude to
      fix it and the log one tap away.

  Hosted, Open Print shows disabled with `ClayWeb.ChatOnly`'s hint, a
  version's card says to undo in the chat instead of offering Undo, and the
  buttons ask Clay rather than Claude.
  """
  use ClayWeb, :html

  alias ClayWeb.{ChatComponents, ChatOnly}
  alias ClayWeb.Chat.Turn

  ## Print files

  attr :entry, :map, required: true, doc: "a chat entry of kind files"
  attr :project, :any, required: true

  def files_card(assigns) do
    entry = assigns.entry
    files = for %{"label" => l, "path" => p} <- entry["files"] || [], do: {l, p}

    download =
      Enum.find_value(files, fn {_label, path} ->
        ChatComponents.download_url(assigns.project, path)
      end)

    assigns =
      assign(assigns,
        title:
          case entry["open"] do
            "export" -> "Print files ready"
            "laser" -> "Laser files ready"
            _ -> entry["title"]
          end,
        facts: facts(entry["text"]),
        image: entry["image"] && ChatComponents.file_url(assigns.project, entry["image"]),
        download: download
      )

    ~H"""
    <.card title={@title} meta={@facts} class="kc-card">
      <:media :if={@image} class="kc-plates">
        <img src={@image} alt="The print plates" loading="lazy" />
      </:media>
      <:action :if={@download}>
        <.button variant="tinted" size="sm" icon="hero-arrow-down-tray-mini" href={@download} download>
          Download
        </.button>
      </:action>
      <:action :if={@entry["open"] == "export"}>
        <.button
          size="sm"
          icon="hero-printer-mini"
          disabled={ChatOnly.on?()}
          title={ChatOnly.on?() && ChatOnly.hint()}
          phx-click="export_open"
        >
          Open Print
        </.button>
      </:action>
      <:action :if={@entry["open"] == "laser"}>
        <.button
          size="sm"
          icon="hero-scissors-mini"
          disabled={ChatOnly.on?()}
          title={ChatOnly.on?() && ChatOnly.hint()}
          phx-click="laser_open"
        >
          Open Laser
        </.button>
      </:action>
      <:action :if={@entry["open"] == "assemble"}>
        <.button size="sm" icon="hero-list-bullet-mini" phx-click="tab" phx-value-tab="assemble">
          Step by step
        </.button>
      </:action>
    </.card>
    """
  end

  @doc ~S'"1 plate, 31 min, 9 g PLA, sliced in Bambu Studio" reads "1 plate · 31 min · 9 g PLA".'
  def facts(nil), do: nil

  def facts(text) do
    text
    |> String.split(~r/,\s*/)
    |> Enum.reject(&(&1 =~ ~r/^(sliced|via|using) /i))
    |> Enum.join(" · ")
  end

  ## Plugin runs

  # Plugins whose run reads as a verb on the objects it changed.
  @verbs %{
    "texture" => "Textured",
    "emboss" => "Embossed",
    "relief" => "Added a relief to",
    "mirror" => "Mirrored",
    "split" => "Split",
    "repair" => "Repaired",
    "simplify" => "Simplified",
    "thread" => "Threaded",
    "threadlib" => "Threaded",
    "threads_scad" => "Threaded",
    "tolerance" => "Adjusted the fit of",
    "print_extras" => "Set print settings for",
    "step_import" => "Imported",
    "gridfinity_label" => "Labeled"
  }

  attr :entry, :map, required: true, doc: "a chat entry of kind plugin"
  attr :project, :any, required: true
  attr :names, :map, default: %{}

  def plugin_card(%{entry: %{"status" => "cancelled"}} = assigns) do
    ~H"""
    <p class="kc-status">{@entry["title"]}{on(@entry, @names)} was cancelled</p>
    """
  end

  def plugin_card(%{entry: %{"status" => status}} = assigns) when status != "ok" do
    ~H"""
    <.notice
      tone="fail"
      title={"#{@entry["title"]}#{on(@entry, @names)} #{if @entry["status"] == "rejected", do: "was turned down", else: "didn't work"}"}
    >
      <span class="break-words">{@entry["message"]}</span>
    </.notice>
    """
  end

  def plugin_card(assigns) do
    %{entry: entry, project: project} = assigns
    before = entry["before"] && ChatComponents.revision_thumb(project, entry["before"])

    assigns =
      assign(assigns,
        id: "plugin-card-#{entry["run"]}",
        headline: headline(entry, assigns.names),
        after_url: entry["image"] && ChatComponents.file_url(project, entry["image"]),
        before_url: before,
        settings: settings(entry["params"] || [])
      )

    ~H"""
    <.card
      id={@id}
      title={@headline}
      meta={@entry["mode"] == "plan" && "A plan: nothing changed yet"}
      class="kc-card"
    >
      <:media :if={@after_url} class="kc-ba">
        <span :if={@before_url} class="kc-ba-pane">
          <img src={@before_url} alt="Before" loading="lazy" class="kc-quad" />
          <span class="kc-ba-tag">Before</span>
        </span>
        <span class="kc-ba-pane">
          <img src={@after_url} alt={if @before_url, do: "After", else: ""} loading="lazy" />
          <span :if={@before_url} class="kc-ba-tag">After</span>
        </span>
      </:media>
      <p :if={prose?(@entry["summary"])} class="kc-card-text">{@entry["summary"]}</p>
      <.notice :for={w <- @entry["warnings"] || []} tone="warn" class="mt-2">{w}</.notice>
      <details
        :if={@settings != []}
        class="kc-card-more"
        phx-mounted={JS.ignore_attributes(["open"])}
      >
        <summary>
          Settings <.glyph name="hero-chevron-down-micro" class="kc-chev size-4" />
        </summary>
        <dl>
          <div :for={{k, v} <- @settings}>
            <dt>{k}</dt>
            <dd>{v}</dd>
          </div>
        </dl>
      </details>
      <:action :if={@entry["before"] && @entry["revision"]}>
        <.button
          size="sm"
          icon="hero-arrow-uturn-left-mini"
          disabled={ChatOnly.on?()}
          title={ChatOnly.on?() && ChatOnly.hint()}
          phx-click="undo"
          phx-value-n={@entry["before"]}
        >
          Undo
        </.button>
      </:action>
      <:action>
        <.button
          size="sm"
          variant="plain"
          phx-click={
            show_sheet("plugins-sheet") |> JS.push("plugin_details", value: %{run: @entry["run"]})
          }
        >
          Details
        </.button>
      </:action>
    </.card>
    """
  end

  # A plugin's summary shows only when it reads as words. One that names settings
  # and tools ("enable_support 0 ... export_print") is level 3: Details has it, and
  # the Settings rows say the same thing in words.
  defp prose?(text) when is_binary(text) and text != "",
    do: not Regex.match?(~r/\b[a-z0-9]+_[a-z0-9_]+\b|[{}]/, text)

  defp prose?(_text), do: false

  @doc ~S|The card's headline: "Textured the stand", or the plugin's title on its objects.|
  def headline(entry, names) do
    things = things(entry["objects"], names)

    case {@verbs[entry["plugin"]], things} do
      {nil, nil} -> entry["title"]
      {nil, things} -> "#{entry["title"]} on #{things}"
      {_verb, nil} -> entry["title"]
      {verb, things} -> "#{verb} #{things}"
    end
  end

  defp things([_ | _] = ids, names) do
    ids
    |> Enum.map(&("the " <> object_name(&1, names)))
    |> join_words()
  end

  defp things(_ids, _names), do: nil

  defp on(entry, names) do
    case things(entry["objects"], names) do
      nil -> ""
      things -> " on #{things}"
    end
  end

  defp object_name(id, names) do
    case Map.get(names, id) do
      nil -> Turn.humanize(id)
      name -> name
    end
  end

  defp join_words([one]), do: one
  defp join_words(many), do: Enum.join(Enum.drop(many, -1), ", ") <> " and " <> List.last(many)

  @doc """
  A run's settings as words. A value that is a JSON object (some plugins pass
  their settings through as one) becomes a row per key: `{"enable_support":"0"}`
  reads "Enable support: off".
  """
  def settings(params) do
    Enum.flat_map(params, fn
      [label, value] when is_binary(value) ->
        case Jason.decode(value) do
          {:ok, %{} = map} -> Enum.map(map, fn {k, v} -> {sentence(k), word(v)} end)
          _ -> [{label, value}]
        end

      [label, value] ->
        [{to_string(label), word(value)}]

      _ ->
        []
    end)
  end

  defp sentence(key) do
    case Turn.humanize(to_string(key)) do
      "" -> ""
      <<first::utf8, rest::binary>> -> String.upcase(<<first::utf8>>) <> rest
    end
  end

  defp word(v) when v in [true, "true", "1", 1], do: "on"
  defp word(v) when v in [false, "false", "0", 0], do: "off"
  defp word(v) when is_binary(v), do: v
  defp word(v), do: inspect(v)

  ## A turn's version

  attr :entry, :map, required: true, doc: "a stream item of kind revision"

  @doc """
  The version a turn saved: its thumbnail (a cube glyph holds its place until
  the render draws it), its number, Show (the version in History) and Undo
  (back to the version before; only on the newest card).
  What changed is the reply right above it, so the card doesn't repeat it.
  """
  attr :project, :any, default: nil

  def revision_card(assigns) do
    thumb = assigns.entry["thumb_url"] || fallback_revision_thumb(assigns.project)

    assigns =
      assign(assigns,
        thumb: thumb,
        fallback_thumb?: is_nil(assigns.entry["thumb_url"]) and not is_nil(thumb),
        undo: assigns.entry["latest"] && assigns.entry["before"],
        chat_only: ChatOnly.on?()
      )

    ~H"""
    <.card
      class="kc-card kc-rev"
      title={"Saved as version #{@entry["n"]}"}
      meta={@undo && @chat_only && "To undo, ask Clay in the chat."}
    >
      <:media class="kc-rev-thumb">
        <img
          :if={@thumb}
          src={@thumb}
          alt=""
          loading="lazy"
          class={if @fallback_thumb?, do: "size-full object-contain", else: "kc-quad"}
        />
        <span :if={!@thumb} class="text-caption font-semibold text-label-2 tabular-nums">
          v{@entry["n"]}
        </span>
      </:media>
      <:action>
        <.button
          size="sm"
          phx-click={show_version(@entry["n"])}
        >
          Show
        </.button>
      </:action>
      <:action :if={@undo && !@chat_only}>
        <.button
          size="sm"
          icon="hero-arrow-uturn-left-mini"
          phx-click="undo"
          phx-value-n={@entry["before"]}
        >
          Undo
        </.button>
      </:action>
    </.card>
    """
  end

  defp fallback_revision_thumb(%Clay.Project{} = project) do
    views = Clay.Project.views_png(project)
    thumb = Clay.Thumbnails.path(project)

    cond do
      File.exists?(views) -> Clay.Project.url(project, views)
      File.exists?(thumb) -> Clay.Project.url(project, thumb)
      true -> nil
    end
  end

  defp fallback_revision_thumb(_), do: nil

  # The History sheet open on version n.
  defp show_version(n) do
    JS.push("sheet", value: %{sheet: :history}) |> JS.push("history_pick", value: %{n: n})
  end

  ## Template offers

  attr :entry, :map, required: true, doc: "a chat entry of kind template"

  @doc """
  A template that can make what you asked for, offered before the agent
  starts: its picture, its name and what it makes. Use the template opens it
  in Add with the template picked; Ask Claude instead sends the request to
  the agent. Once settled (something was said after it) only Use stays.
  """
  def template_card(assigns) do
    ~H"""
    <.card
      id={"offer-#{@entry["id"]}"}
      class="kc-card kc-rev kc-offer"
      title="A template can make this"
      meta={"#{@entry["title"]} · no AI turn needed"}
    >
      <:media :if={@entry["image"]} class="kc-offer-thumb">
        <img src={"/templates/#{@entry["image"]}"} alt="" loading="lazy" />
      </:media>
      <p class="kc-card-text">{@entry["description"]}</p>
      <:action>
        <.button
          id={"offer-use-#{@entry["id"]}"}
          variant="tinted"
          size="sm"
          phx-click="template_use"
          phx-value-name={@entry["template"]}
        >
          Use the template
        </.button>
      </:action>
      <:action :if={!@entry["settled"]}>
        <.button
          id={"offer-decline-#{@entry["id"]}"}
          variant="plain"
          size="sm"
          phx-click="template_decline"
          phx-value-id={@entry["id"]}
        >
          Ask {ChatOnly.agent_name()} instead
        </.button>
      </:action>
    </.card>
    """
  end

  ## Render errors

  attr :error, :string, required: true, doc: "the render log"
  attr :names, :map, default: %{}

  @doc """
  A render that failed, pinned at the end of the transcript (6.5): a plain
  headline, the first useful line of the log in words, Ask Claude to fix it,
  Details (the whole log in `render_log_sheet/1`), and a close button.
  """
  def render_error(assigns) do
    {headline, why} = explain(assigns.error, assigns.names)
    assigns = assign(assigns, headline: headline, why: why)

    ~H"""
    <div id="render-error-card" class="kc-error" role="alert">
      <div class="kc-error-head">
        <.status tone="fail" glyph="cross" />
        <div class="min-w-0 flex-1">
          <p class="kc-error-title">{@headline}</p>
          <p :if={@why} class="kc-error-why">{@why}</p>
        </div>
        <.icon_button
          icon="hero-x-mark-mini"
          label="Dismiss"
          size="sm"
          phx-click="dismiss_render_error"
        />
      </div>
      <div class="kc-error-actions">
        <.button
          variant="tinted"
          size="sm"
          icon="hero-sparkles-mini"
          phx-click="quick"
          phx-value-prompt={fix_prompt(@error)}
        >
          Ask {ChatOnly.agent_name()} to fix it
        </.button>
        <.button size="sm" variant="plain" phx-click={show_sheet("render-log-sheet")}>
          Details
        </.button>
      </div>
    </div>
    """
  end

  attr :error, :string, required: true, doc: "the render log"

  @doc """
  The sheet Details opens from `render_error/1`, with the whole log in mono.
  The page renders it beside its other modal sheets, never inside the chat
  sheet, so its scrim covers the header too.
  """
  def render_log_sheet(assigns) do
    ~H"""
    <.sheet id="render-log-sheet" title="Render log" detents={[:large]}>
      <pre class="kc-log-pre">{@error}</pre>
    </.sheet>
    """
  end

  @doc "What Ask Claude to fix it sends."
  def fix_prompt(log) do
    """
    The model doesn't render. The log:

    #{String.slice(log, 0, 2000)}

    Fix it and render again.\
    """
  end

  @doc """
  A render log in words: `{headline, why}`. The headline names the part when
  the log is one part's (`stand: ...`); `why` is the first error line, made
  plain, or nil.
  """
  def explain(log, names \\ %{}) do
    {part, body} =
      case Regex.run(~r/\A([a-z0-9_]+): (.*)\z/s, String.trim(log || "")) do
        [_, id, body] -> {"The #{lower(object_name(id, names))} didn't render", body}
        _ -> {"The model didn't render", log || ""}
      end

    {part, body |> String.split("\n") |> Enum.find_value(&plain/1)}
  end

  defp lower(<<a::utf8, b::utf8, rest::binary>> = name) do
    if String.upcase(<<b::utf8>>) == <<b::utf8>>,
      do: name,
      else: String.downcase(<<a::utf8>>) <> <<b::utf8>> <> rest
  end

  defp lower(name), do: name

  defp plain(line) do
    line = String.trim(line)
    at = with [_, n] <- Regex.run(~r/line (\d+)/, line), do: "Line #{n} "

    cond do
      m = Regex.run(~r/unknown (?:variable|function|module) ["'`]?([\w$]+)/i, line) ->
        "#{at || "It "}uses #{Enum.at(m, 1)}, which isn't defined."

      m = Regex.run(~r/Can't open (?:include file|library|input file) ['"]?([^'"]+)/i, line) ->
        "It can't find #{Path.basename(Enum.at(m, 1))}."

      line =~ ~r/Parser error|syntax error/i ->
        "#{at || "A line "}has a typo OpenSCAD can't read."

      m = Regex.run(~r/Assertion '(.+)' failed/i, line) ->
        "A check in the model failed: #{Enum.at(m, 1)}."

      line =~ ~r/^ERROR:/ ->
        line
        |> String.replace(~r/^ERROR:\s*/, "")
        |> String.replace(~r/\s*in file [^,]+,\s*/, " ")
        |> String.trim()
        |> sentence_case()

      line =~ ~r/timed out|timeout/i ->
        "It took too long and was stopped."

      true ->
        nil
    end
  end

  defp sentence_case(""), do: nil
  defp sentence_case(<<a::utf8, rest::binary>>), do: String.upcase(<<a::utf8>>) <> rest
end
