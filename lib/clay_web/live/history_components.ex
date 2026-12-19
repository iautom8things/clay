defmodule ClayWeb.HistoryComponents do
  @moduledoc """
  The History sheet (docs/HISTORY.md): every saved version of the design,
  newest first, one tap from restore.
  Every event goes to `ClayWeb.ProjectLive`. Hosted, the agent saves and
  restores: there is no Save, and Restore shows disabled, with a
  `ClayWeb.ChatOnly` notice to ask in the chat.
  """

  use ClayWeb, :html

  alias ClayWeb.{ChatOnly, LocalTime}

  attr :entries, :list, required: true, doc: "Clay.History.list/1"
  attr :has_more, :boolean, default: false
  attr :pick, :integer, default: nil, doc: "the revision shown in detail"
  attr :confirm, :boolean, default: false
  attr :restoring, :integer, default: nil
  attr :now, :any, required: true, doc: "DateTime for relative times"
  attr :tz_offset, :integer, default: nil, doc: "the viewer's UTC offset (ClayWeb.LocalTime)"
  attr :loading, :boolean, default: false
  attr :failed, :boolean, default: false
  attr :show, :boolean, default: false, doc: "whether the sheet is open"
  attr :tab, :string, default: "chat", doc: "the active tab when History was opened"

  @doc """
  The History sheet: the versions as a timeline, and one version's detail
  pushed inside it, with Restore. It is always in the page; `show` opens it.
  """
  def history_sheet(assigns) do
    assigns =
      assign(assigns,
        entry: assigns.pick && Enum.find(assigns.entries, &(&1["n"] == assigns.pick))
      )

    ~H"""
    <section
      id="history-sheet"
      class="studio-chapter-detail glass-strong"
      hidden={!@show}
      data-show={to_string(@show)}
      role="region"
      aria-label="Talk History"
    >
      <div class="studio-detail-heading">
        <.button
          :if={@entry}
          id="history-back"
          variant="plain"
          phx-click={JS.push("history_pick", value: %{n: ""})}
        >
          History
        </.button>
        <h2>{if @entry, do: "Version #{@entry["n"]}", else: "History"}</h2>
        <.button
          id="history-close"
          variant="plain"
          aria-label="Close"
          phx-click={JS.push("sheet", value: %{sheet: ""})}
        >
          {close_label(@tab)}
        </.button>
      </div>
      <p id="history-loading" data-detail-loading hidden={!@loading} role="status">
        Loading saved versions…
      </p>
      <.notice
        :if={@show and @failed}
        id="history-load-failed"
        tone="fail"
        title="Could not load History"
      >
        Close this sheet and try again.
      </.notice>
      <div :if={@show and !@loading and !@failed} class="space-y-5 pt-1">
        <.history_detail
          :if={@entry}
          entry={@entry}
          confirm={@confirm}
          restoring={@restoring}
          now={@now}
          tz_offset={@tz_offset}
        />
        <.history_list
          :if={!@entry}
          entries={@entries}
          has_more={@has_more}
          restoring={@restoring}
          now={@now}
          tz_offset={@tz_offset}
        />
      </div>
    </section>
    """
  end

  attr :entries, :list, required: true
  attr :has_more, :boolean, default: false
  attr :restoring, :integer, default: nil
  attr :now, :any, required: true
  attr :tz_offset, :integer, default: nil

  defp history_list(assigns) do
    ~H"""
    <ChatOnly.hint_notice
      :if={@entries != []}
      id="history-chat-only"
      text="To go back to a version, ask Clay in the chat."
    />
    <%!-- Keyed by the newest revision, so the label clears once a version is saved. --%>
    <.form
      :if={!ChatOnly.on?()}
      for={%{}}
      id={"history-save-#{List.first(@entries, %{})["n"]}"}
      phx-submit="history_save"
      class="flex items-center gap-2"
    >
      <.text_field
        name="label"
        label="Version name"
        placeholder="Name this version"
        maxlength="80"
        autocomplete="off"
        class="flex-1 min-w-0"
      />
      <.button type="submit" icon="hero-bookmark-mini" disabled={@restoring != nil}>Save</.button>
    </.form>
    <div :if={@restoring} class="flex items-center gap-2.5 px-1 text-subhead text-label-2">
      <.ring size="sm" label="Restoring" /> Restoring version {@restoring}
    </div>
    <.empty_state :if={@entries == []} id="history-empty" icon="hero-clock" title="No versions yet">
      <%= if ChatOnly.on?() do %>
        Clay saves one after each change it makes.
      <% else %>
        Claude saves one after each change it makes, and Clay saves one before you edit. Save keeps what you have now.
      <% end %>
    </.empty_state>
    <.group :if={@entries != []} header="Versions">
      <ul id="history-list" class="k-hist-list">
        <li :for={entry <- @entries} id={"revision-#{entry["n"]}"}>
          <.list_row
            title={clean_label(entry["label"])}
            subtitle={ago_title(entry["at"], @now, @tz_offset)}
            chevron
            phx-click="history_pick"
            phx-value-n={entry["n"]}
          >
            <:leading><.version_thumb url={entry["thumb_url"]} /></:leading>
            <:trailing>
              <.glyph
                name={source_glyph(entry["source"])}
                label={source_label(entry["source"])}
                class="size-4.5 text-label-2"
              />
            </:trailing>
          </.list_row>
        </li>
      </ul>
      <div :if={@has_more} class="pt-3 flex justify-center">
        <.button
          id="history-more"
          variant="plain"
          size="sm"
          phx-click="sheet"
          phx-value-sheet="history"
          phx-value-limit={length(@entries) + 25}
        >
          Show older versions
        </.button>
      </div>
    </.group>
    """
  end

  attr :entry, :map, required: true
  attr :confirm, :boolean, default: false
  attr :restoring, :integer, default: nil
  attr :now, :any, required: true
  attr :tz_offset, :integer, default: nil

  defp history_detail(assigns) do
    ~H"""
    <div id={"revision-detail-#{@entry["n"]}"} class="space-y-5">
      <div class="flex items-center gap-4">
        <.version_thumb url={@entry["thumb_url"]} class="size-28 rounded-card" />
        <div class="min-w-0 space-y-1">
          <p class="text-headline line-clamp-3">{clean_label(@entry["label"])}</p>
          <p class="text-subhead text-label-2">
            {ago_title(@entry["at"], @now, @tz_offset)} · {clock(@entry["at"], @tz_offset)}
          </p>
          <p class="text-subhead text-label-2 flex items-center gap-1.5">
            <.glyph name={source_glyph(@entry["source"])} class="size-4" />{source_label(
              @entry["source"]
            )}
          </p>
        </div>
      </div>
      <div :if={@restoring == @entry["n"]} class="flex items-center gap-2.5 px-1 text-subhead">
        <.ring size="sm" label="Restoring" /> Restoring version {@entry["n"]}
      </div>
      <.button
        :if={is_nil(@restoring)}
        id="history-restore"
        variant="filled"
        size="lg"
        block
        icon="hero-arrow-uturn-left-mini"
        disabled={ChatOnly.on?()}
        phx-click="history_restore"
        phx-value-n={@entry["n"]}
      >
        Restore this version
      </.button>
      <ChatOnly.hint_notice
        id="history-restore-chat-only"
        text="To go back to this version, ask Clay in the chat."
      />
      <.group :if={(@entry["files"] || []) != []}>
        <.disclosure
          id={"revision-files-#{@entry["n"]}"}
          title="Files"
          subtitle={files_count(@entry["files"])}
        >
          <p class="font-mono text-footnote text-label-2 break-words">
            {Enum.join(@entry["files"], ", ")}
          </p>
        </.disclosure>
      </.group>
    </div>
    """
  end

  attr :url, :string, default: nil
  attr :class, :any, default: "size-12"

  # views.png is a grid of four views with the iso one top left; a row shows just that one.
  defp version_thumb(assigns) do
    ~H"""
    <.thumbnail size="tile" class={["shrink-0", @class]}>
      <img :if={@url} src={@url} alt="" loading="lazy" decoding="async" class="k-hist-quarter" />
      <.glyph :if={!@url} name="hero-cube-transparent" class="size-5 text-label-3 m-auto" />
    </.thumbnail>
    """
  end

  defp source_glyph("agent"), do: "hero-sparkles-mini"
  defp source_glyph("restore"), do: "hero-arrow-uturn-left-mini"
  defp source_glyph(_), do: "hero-user-mini"

  defp source_label("agent"), do: "Saved by #{ChatOnly.agent_name()}"
  defp source_label("restore"), do: "Saved before a restore"
  defp source_label(_), do: "Saved by you"

  defp files_count([_]), do: "1 file"
  defp files_count(files), do: "#{length(files)} files"

  defp close_label("chat"), do: "Back to Talk"
  defp close_label("checks"), do: "Back to Checks"
  defp close_label(_), do: "Back to Parts"

  defp clean_label(label) when is_binary(label) do
    label
    |> String.replace(~r/\s*\(#[0-9a-fA-F]{6}\)/, "")
    |> String.replace(~r/\bto\s+#[0-9a-fA-F]{6}\b/i, "color")
    |> String.replace(~r/#[0-9a-fA-F]{6}\b/, "custom color")
    |> String.replace(~r/\s{2,}/, " ")
    |> String.trim()
  end

  defp clean_label(other), do: other

  defp ago_title(at, now, offset) do
    case ago(at, now, offset) do
      <<first::utf8, rest::binary>> -> String.upcase(<<first::utf8>>) <> rest
      other -> other
    end
  end

  @doc """
  `at` (ISO 8601) relative to `now`: just now, 3 min ago, 2 h ago, yesterday,
  or the date on the viewer's clock (`offset`, see `ClayWeb.LocalTime`).
  """
  def ago(at, now, offset \\ nil) do
    case DateTime.from_iso8601(to_string(at)) do
      {:ok, t, _} ->
        s = DateTime.diff(now, t)

        cond do
          s < 60 -> "just now"
          s < 3600 -> "#{div(s, 60)} min ago"
          s < 86_400 -> "#{div(s, 3600)} h ago"
          s < 2 * 86_400 -> "yesterday"
          true -> Calendar.strftime(LocalTime.to_local(t, offset), "%b %-d")
        end

      _ ->
        ""
    end
  end

  defp clock(at, offset) do
    case DateTime.from_iso8601(to_string(at)) do
      {:ok, t, _} -> Calendar.strftime(LocalTime.to_local(t, offset), "%b %-d, %H:%M")
      _ -> ""
    end
  end
end
