defmodule ClayWeb.Chat.Pad do
  @moduledoc "Turn chapters and retained pictures, notes and options."
  use ClayWeb, :html

  alias ClayWeb.Chat.Turn
  alias ClayWeb.ChatComponents
  alias ClayWeb.Project.ChatPanel

  attr :turn, :map, required: true
  attr :project, :map, required: true
  attr :names, :map, default: %{}

  def strip(assigns) do
    ~H"""
    <div
      id={"pad-strip-#{@turn["id"]}"}
      class="kc-turn-chapters kc-pad-feed"
      aria-label="Working chapters"
    >
      <button
        :for={item <- Enum.reverse(@turn["pad"]["recent"])}
        id={"pad-tile-#{item["id"]}"}
        type="button"
        class="kc-turn-chapter kc-pad-row-item"
        data-note={item["note"]}
        data-tone={item["check"] && item["check"]["tone"]}
        phx-click={open(@turn, item["id"], item["area_id"])}
      >
        <.glyph name={note_glyph(item["note"])} class="size-3.5 kc-pad-row-icon" />
        <span :if={item["area_name"]} class="kc-pad-row-area">{item["area_name"]}</span>
        <span :if={item["area_name"]} class="sr-only"> · </span>
        <span :if={item["note"]} class="kc-pad-row-kind">{caption(item, @names)}</span>
        <span :if={item["note"]} class="sr-only"> · </span>
        <span class="kc-pad-row-text">{item["text"] || caption(item, @names)}</span>
        <span :if={item["check"]} class="sr-only"> · </span>
        <span :if={item["check"]} class="kc-pad-row-check">{item["check"]["label"]}</span>
      </button>
      <button
        :if={@turn["pad"]["items"] > 6}
        id={"pad-more-#{@turn["id"]}"}
        type="button"
        class="kc-turn-chapter kc-pad-row-more"
        phx-click={open(@turn, nil)}
      >
        +{@turn["pad"]["items"] - 6} more
      </button>
    </div>
    """
  end

  attr :turn, :map, required: true

  def row(assigns) do
    assigns = assign(assigns, :pad, assigns.turn["pad"])

    ~H"""
    <button id={"pad-row-#{@turn["id"]}"} class="kc-pad-row" phx-click={open(@turn, nil)}>
      <.glyph name="hero-photo" class="size-4" />
      <span>{counts(@pad)}</span>
      <.status_text :if={@pad["problems"] > 0} tone="warn">
        {count(@pad["problems"], "problem")}
      </.status_text>
      <.glyph name="hero-chevron-right-micro" class="size-4" />
    </button>
    """
  end

  defp open(turn, item, area \\ nil) do
    show_sheet("pad-sheet")
    |> JS.push("pad_open",
      value: %{
        turn: turn["id"],
        first: turn["pad"]["first"],
        last: turn["pad"]["last"],
        item: item,
        area: area
      }
    )
  end

  attr :comment_form, :any, default: nil
  attr :comment_status, :any, default: nil
  attr :comment_error, :string, default: nil
  attr :commentable, :boolean, default: false
  attr :tz_offset, :integer, default: nil
  attr :pad, :any, required: true
  attr :items, :any, required: true
  attr :project, :map, required: true
  attr :names, :map, default: %{}

  def sheet(assigns) do
    assigns = assign(assigns, :selected, assigns.pad && assigns.pad.selected)
    assigns = assign(assigns, :areas, (assigns.pad && Map.get(assigns.pad, :areas)) || [])
    assigns = assign(assigns, :view, (assigns.pad && Map.get(assigns.pad, :view)) || :turn)

    pictures = if assigns.selected, do: assigns.selected["pictures"] || [], else: []
    assigns = assign(assigns, :pictures, Enum.with_index(pictures))

    ~H"""
    <section
      id="pad-sheet"
      class="studio-chapter-detail glass-strong"
      hidden={is_nil(@pad)}
      data-show={to_string(@pad != nil)}
      role="region"
      aria-label="Chapter detail"
    >
      <div class="studio-detail-heading">
        <h2>Chapter detail</h2>
        <.button id="chapter-detail-close" variant="plain" phx-click="pad_close">
          Back to Talk
        </.button>
      </div>
      <p :if={!@pad} data-detail-loading role="status">Loading working material…</p>
      <div :if={@pad} class="kc-pad-content">
        <div :if={@areas != []} id="pad-views" class="kc-pad-views" aria-label="Draft views">
          <.chip
            id="pad-view-all"
            variant="filter"
            selected={@view in [:turn, :all]}
            phx-click={change_view("all")}
          >
            All
          </.chip>
          <.chip
            :for={area <- @areas}
            id={"pad-view-#{area["id"]}"}
            variant="filter"
            selected={@view == area["id"]}
            phx-click={change_view(area["id"])}
          >
            {area["name"]}
          </.chip>
        </div>
        <p class="kc-pad-hint">
          {if is_binary(@view),
            do: "Working material from this draft.",
            else: "Working material from this turn."} Nothing here is saved to your design.
        </p>
        <div :if={@selected} id="pad-hero" tabindex="-1" class="kc-pad-hero">
          <div :for={{rel, index} <- @pictures} :if={!@selected["options"]}>
            <%= if url = ChatComponents.file_url(@project, rel) do %>
              <button
                id={if index == 0, do: "pad-hero-picture", else: "pad-hero-picture-#{index}"}
                class="kc-pad-picture"
                phx-click={ChatPanel.view_image(url, caption(@selected, @names))}
                aria-label="Enlarge picture"
              >
                <img src={url} alt={caption(@selected, @names)} />
              </button>
            <% else %>
              <.empty_state icon="hero-photo" title="This picture is no longer kept" />
            <% end %>
          </div>
          <.options item={@selected} project={@project} />
          <p class="kc-pad-caption">{caption(@selected, @names)}</p>
          <p :if={@selected["text"]} class="kc-pad-note">{@selected["text"]}</p>
          <.status_text :if={@selected["check"]} tone={@selected["check"]["tone"]}>
            {@selected["check"]["label"]}
          </.status_text>
          <time class="kc-pad-time" datetime={@selected["at"]}>
            {time(@selected["at"], @tz_offset)}
          </time>
        </div>
        <.empty_state
          :if={!@selected}
          icon="hero-photo"
          title={
            if is_binary(@view),
              do: "Nothing from this draft yet",
              else: "Nothing from this turn is left"
          }
        />
        <section
          :if={Map.get(@pad, :questions, []) != []}
          id="chapter-questions"
          aria-label="Turn questions"
        >
          <div
            :for={question <- Map.get(@pad, :questions, [])}
            id={"chapter-question-#{question["id"]}"}
          >
            <p>{question["text"]}</p>
            <div :for={option <- ClayWeb.Chat.Question.options(question, @project)}>
              <p>{option.label}</p>
              <p :if={option.detail}>{option.detail}</p>
              <.button
                :if={option.url}
                variant="plain"
                phx-click={ChatPanel.view_image(option.url, option.label)}
              >
                Enlarge question picture
              </.button>
              <.status_text :if={option.image? && !option.url} tone="note">
                This picture is no longer kept
              </.status_text>
            </div>
          </div>
        </section>
        <section :if={Map.get(@pad, :comments, []) != []} id="chapter-comments" aria-label="Comments">
          <.comment
            :for={comment <- Map.get(@pad, :comments, [])}
            entry={comment}
            id_prefix="chapter-comment"
          />
        </section>
        <div id="pad-items" phx-update="stream" class="kc-pad-grid">
          <div :for={{id, item} <- @items} id={id}>
            <.tile
              id={"#{id}-pick"}
              item={item}
              project={@project}
              names={@names}
              areas={@areas}
              action={JS.push("pad_pick", value: %{item: item["id"]}) |> JS.focus(to: "#pad-hero")}
              selected={@selected && @selected["id"] == item["id"]}
            />
          </div>
        </div>
      </div>
      <div :if={@pad && (@commentable || @comment_status)} class="studio-detail-comment">
        <div class="flex flex-col gap-2">
          <.form
            :if={@selected && @commentable && @comment_form}
            for={@comment_form}
            id="pad-comment-form"
            phx-change="pad_comment"
            phx-submit="pad_comment"
            class="flex flex-col gap-2"
          >
            <label for="pad-comment-text" class="text-footnote text-label-2">
              {commenting_on(@selected, @names)}
            </label>
            <.text_field
              id="pad-comment-text"
              name={@comment_form[:text].name}
              value={@comment_form[:text].value}
              label="Comment"
              placeholder="Tell the agent what to change"
              errors={List.wrap(@comment_error)}
              aria-describedby={@comment_status && "pad-comment-status"}
            />
            <.button
              id="pad-comment-send"
              type="submit"
              variant="filled"
              phx-disable-with="Sending…"
              class="self-end"
            >
              Comment
            </.button>
          </.form>
          <.delivery
            :if={@comment_status}
            id="pad-comment-status"
            state={@comment_status["state"]}
          />
        </div>
      </div>
    </section>
    """
  end

  attr :entry, :map, required: true
  attr :id_prefix, :string, default: "pad-comment"

  def comment(assigns) do
    ~H"""
    <div id={"#{@id_prefix}-#{@entry["id"]}"} class="kc-user kc-pad-comment">
      <p class="kc-user-note">
        <.glyph name="hero-chat-bubble-left-mini" class="size-3.5" />
        {if @entry["label"], do: "About the note: #{@entry["label"]}", else: "About this picture"}
        <span :if={@entry["area_name"]}>in the draft {@entry["area_name"]}</span>
      </p>
      <div class="kc-bubble" phx-no-format>{@entry["text"]}</div>
      <.delivery state={@entry["state"]} />
    </div>
    """
  end

  attr :id, :string, default: nil
  attr :state, :string, required: true

  defp delivery(assigns) do
    {text, glyph} =
      case assigns.state do
        "waiting" ->
          {"The agent reads this at its next step", nil}

        "received" ->
          {"The agent has it", "hero-check-mini"}

        "next" ->
          {"Goes with your next message", "hero-clock-mini"}

        "dropped" ->
          {"Not sent: you started a new conversation", "hero-x-mark-mini"}
      end

    assigns = assign(assigns, text: text, glyph: glyph)

    ~H"""
    <span id={@id} class="kc-user-note" role="status" aria-live="polite">
      <.ring :if={!@glyph} size="sm" tone="label" />
      <.glyph :if={@glyph} name={@glyph} class="size-3.5" />
      {@text}
    </span>
    """
  end

  attr :id, :string, required: true
  attr :item, :map, required: true
  attr :project, :map, required: true
  attr :names, :map, default: %{}
  attr :action, :any, required: true
  attr :selected, :boolean, default: false
  attr :areas, :list, default: []

  @doc "A working picture, note or set of options, also used by the Draft tab."
  def tile(assigns) do
    assigns = assign(assigns, :url, picture(assigns.project, assigns.item))
    assigns = assign(assigns, :letter, area_letter(assigns.areas, assigns.item["area_id"]))
    assigns = assign(assigns, :caption, tile_caption(assigns.item, assigns.names, assigns.letter))
    assigns = assign(assigns, :options, assigns.item["options"] || [])

    ~H"""
    <button
      id={@id}
      class={["kc-pad-tile", @item["note"] && "kc-pad-tile-note", @options != [] && "kc-pad-options"]}
      phx-click={@action}
      aria-label={@caption}
      aria-pressed={to_string(@selected)}
    >
      <span :if={@item["area_name"]} class="kc-pad-area" aria-label={@caption}>
        {@item["area_name"]}
      </span>
      <span :if={@options != []} class="kc-pad-option-pictures">
        <span :for={option <- Enum.take(@options, 3)}>
          <%= if url = option_url(@project, @item, option) do %>
            <img src={url} alt={option_caption(option)} loading="lazy" />
          <% else %>
            <span
              class="kc-pad-placeholder"
              aria-label={option["error"] || "This picture is no longer kept"}
            >
              <.glyph name="hero-photo" class="size-6" />
            </span>
          <% end %>
        </span>
      </span>
      <img :if={@url && @options == []} src={@url} alt="" loading="lazy" />
      <span
        :if={!@url && @options == []}
        class="kc-pad-placeholder"
        aria-label={
          if @item["pictures"] != [],
            do: "This picture is no longer kept",
            else: caption(@item, @names)
        }
      >
        <.glyph name={note_glyph(@item["note"])} class="size-6" />
      </span>
      <span :if={@item["note"] && @url} aria-label={caption(@item, @names)}>
        <.glyph name={note_glyph(@item["note"])} class="size-4" />
      </span>
      <span class="kc-pad-tile-caption">
        {if @options == [],
          do: @item["text"] || caption(@item, @names),
          else: count(length(@options), "option")}
      </span>
      <.status_text :if={@item["check"]} tone={@item["check"]["tone"]}>
        {@item["check"]["label"]}
      </.status_text>
    </button>
    """
  end

  attr :item, :map, required: true
  attr :project, :map, required: true

  @doc "Each option's picture, values and render failure, also shown in the catalog."
  def options(assigns) do
    ~H"""
    <div
      :for={{option, index} <- Enum.with_index(@item["options"] || [])}
      id={"pad-option-#{@item["id"]}-#{index}"}
      class="kc-pad-option"
    >
      <p class="kc-pad-caption">{option_caption(option)}</p>
      <%= cond do %>
        <% option["error"] -> %>
          <.status_text tone="fail">{option["error"]}</.status_text>
        <% url = option_url(@project, @item, option) -> %>
          <button
            id={"pad-option-#{@item["id"]}-#{index}-picture"}
            class="kc-pad-picture"
            phx-click={ChatPanel.view_image(url, option_caption(option))}
            aria-label={"Enlarge #{option_caption(option)}"}
          >
            <img src={url} alt={option_caption(option)} />
          </button>
        <% true -> %>
          <.empty_state icon="hero-photo" title="This picture is no longer kept" />
      <% end %>
    </div>
    """
  end

  defp letter(index), do: <<?A + index>>

  defp change_view(view), do: JS.push("pad_view", value: %{view: view})

  defp area_letter(areas, id) do
    case Enum.find_index(areas, &(&1["id"] == id)) do
      nil -> nil
      index -> letter(index)
    end
  end

  defp tile_caption(%{"area_name" => name} = item, names, letter) when is_binary(name) do
    draft = if letter, do: "Draft #{letter}, #{name}", else: "Draft #{name}"
    "#{draft}: #{caption(item, names)}"
  end

  defp tile_caption(item, names, _letter), do: caption(item, names)

  defp commenting_on(item, names) do
    about = item["text"] || caption(item, names)

    if item["area_name"],
      do: "Commenting on #{item["area_name"]}: #{about}",
      else: "Commenting on: #{about}"
  end

  defp option_caption(option) do
    values =
      (option["values"] || %{})
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map_join(", ", fn {key, value} -> "#{Turn.humanize(key)} #{option_value(value)}" end)

    Enum.join(Enum.reject([option["label"], values], &(&1 in [nil, ""])), ": ")
  end

  defp option_value(value) when is_binary(value), do: value
  defp option_value(value), do: Jason.encode!(value)

  defp option_url(project, item, %{"picture" => index}) when is_integer(index) and index >= 0 do
    case Enum.at(item["pictures"] || [], index) do
      nil -> nil
      rel -> ChatComponents.file_url(project, rel)
    end
  end

  defp option_url(_project, _item, _option), do: nil

  defp picture(project, item) do
    case List.first(item["pictures"] || []) do
      nil -> nil
      rel -> ChatComponents.file_url(project, rel)
    end
  end

  defp caption(%{"note" => note}, _names) when is_binary(note), do: String.capitalize(note)

  defp caption(item, names) do
    case Turn.phrase(%{"name" => item["source"], "summary" => item["summary"] || ""}, names) do
      {_, done, _} -> done
      nil -> "Working picture"
    end
  end

  defp note_glyph("measurement"), do: "hero-variable"
  defp note_glyph("decision"), do: "hero-check-circle"
  defp note_glyph("assumption"), do: "hero-question-mark-circle"
  defp note_glyph("problem"), do: "hero-exclamation-triangle"
  defp note_glyph(_), do: "hero-photo"

  defp counts(pad) do
    [{pad["area_count"] || 0, "draft"}, {pad["pictures"], "picture"}, {pad["notes"], "note"}]
    |> Enum.filter(fn {n, _} -> n > 0 end)
    |> Enum.map_join(", ", fn {n, label} -> count(n, label) end)
    |> case do
      "" -> count(pad["items"], "check")
      label -> label
    end
  end

  defp count(n, label), do: "#{n} #{label}#{if n == 1, do: "", else: "s"}"

  defp time(at, offset) do
    case DateTime.from_iso8601(to_string(at)) do
      {:ok, dt, _} -> Calendar.strftime(ClayWeb.LocalTime.to_local(dt, offset), "%H:%M")
      _ -> ""
    end
  end
end
