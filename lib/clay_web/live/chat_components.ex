defmodule ClayWeb.ChatComponents do
  @moduledoc """
  The project chat's transcript (DESIGN.md 5.7, 7.3): how the log is
  arranged for the screen, and how each item draws. User messages are tinted
  bubbles; the agent's replies are plain prose; each run of tool calls is one
  activity line (`ClayWeb.Chat.Turn`); answered questions are compact rows
  (`ClayWeb.Chat.Question`); what a turn made is a result card
  (`ClayWeb.Chat.Cards`). Every event goes to `ClayWeb.ProjectLive`.
  """
  use ClayWeb, :html

  alias Clay.{History, Project}
  alias Clay.Workpad.Comments
  alias ClayWeb.Chat.{Cards, Pad, Question, Turn}

  @doc """
  Orders a chat log for the screen and finds the open question.

  The agent's closing text streams in after its question, but the question
  belongs last in its turn, so each question moves to just before the next
  user message and is marked `"answered"`, with that message as `"answer"`.
  A user message that is one of the question's options is marked `"picked"`:
  the answered row stands in for it. A `question_dismissed` entry naming the
  open question marks it `"dismissed"`, and the next turn's start marks it
  `"passed"`; either closes it unanswered. The last question of the log with
  none of these after it is open: it comes back as the second element, not in
  the list, since the page pins it above the composer. Questions it replaced
  stay in the list, unanswered.

  Then each run of tool calls becomes one turn (`ClayWeb.Chat.Turn.group/2`),
  and the versions the agent saved (`revisions`, from `Clay.History.list/1`)
  become cards at the end of their turn.

  Options: `running` (the agent is working, so a turn that ends the log is
  still running) and `revisions`.
  """
  def arrange(history, opts \\ []) do
    running? = opts[:running] == true

    received =
      for %{"kind" => "turn_start", "requests" => ids} <- history,
          id <- ids,
          into: MapSet.new(),
          do: id

    message_states =
      Enum.reduce(history, %{}, fn
        %{"kind" => "message_state", "message" => id} = change, acc when is_binary(id) ->
          Map.update(acc, id, [change], &(&1 ++ [change]))

        _, acc ->
          acc
      end)

    history =
      Enum.flat_map(history, fn
        %{"kind" => "message_state"} ->
          []

        %{"kind" => "user", "id" => id} = entry ->
          entry =
            Enum.reduce(Map.get(message_states, id, []), entry, &apply_message_state(&2, &1))

          entry =
            if MapSet.member?(received, id),
              do:
                Map.merge(entry, %{"received" => true, "delivery_state" => "started_next_turn"}),
              else: entry

          [entry]

        entry ->
          [entry]
      end)

    comments = Map.new(Comments.fold(history), &{&1["id"], &1})

    history =
      Enum.flat_map(history, fn
        %{"kind" => "pad_comment_state"} ->
          []

        %{"kind" => "pad_comment", "id" => id} ->
          case comments[id] do
            nil ->
              []

            %{"state" => "waiting"} = comment when not running? ->
              [Map.put(comment, "state", "next")]

            comment ->
              [comment]
          end

        %{"kind" => "pad_comment"} ->
          []

        entry ->
          [entry]
      end)

    {acc, pending} =
      Enum.reduce(history, {[], []}, fn
        %{"kind" => "question"} = q, {acc, pending} ->
          {acc, [q | pending]}

        %{"kind" => "user"} = user, {acc, pending} ->
          answered = Enum.map(pending, &answered(&1, user["text"]))
          {[pick(user, List.first(pending)) | answered ++ acc], []}

        %{"kind" => "question_dismissed", "question" => id},
        {acc, [%{"id" => id} = open | rest]} ->
          {[dismissed(open) | rest ++ acc], []}

        %{"kind" => "question_dismissed"}, state ->
          state

        %{"kind" => "turn_start"} = start, {acc, [open | rest]} ->
          {[start, passed(open) | rest ++ acc], []}

        entry, {acc, pending} ->
          {[entry | acc], pending}
      end)

    {entries, open} =
      case pending do
        [] -> {Enum.reverse(acc), nil}
        [open | replaced] -> {Enum.reverse(replaced ++ acc), open}
      end

    # A plugin run's version has its own card.
    plugin_revs = for %{"kind" => "plugin", "revision" => n} <- history, do: n

    cards =
      (opts[:revisions] || [])
      |> revision_cards()
      |> Enum.reject(&(&1["n"] in plugin_revs))

    entries =
      entries
      |> settle_offers()
      |> place_revisions(cards)
      |> Turn.group(running: opts[:running] || false)
      |> coalesce_switches()

    {entries, open}
  end

  @doc "Whether a chat entry is an agent-switch status divider pill."
  def agent_switch?(%{"kind" => "status", "switch" => %{}}), do: true
  def agent_switch?(%{"kind" => "status", "text" => "Switched the agent to " <> _}), do: true
  def agent_switch?(_), do: false

  # Consecutive agent switches before any turn or message collapse to the latest one.
  defp coalesce_switches(entries) do
    entries
    |> Enum.reduce([], fn entry, acc ->
      case acc do
        [prev | rest] ->
          if agent_switch?(entry) and agent_switch?(prev),
            do: [entry | rest],
            else: [entry | acc]

        [] ->
          [entry]
      end
    end)
    |> Enum.reverse()
  end

  @doc """
  The template offer (`Clay.TemplateRouter`) still waiting for a choice in
  arranged entries: the newest one, unless something was said after it.
  """
  def open_offer(entries) do
    case entries |> Enum.reverse() |> Enum.find(&(&1["kind"] == "template")) do
      %{"settled" => true} -> nil
      offer -> offer
    end
  end

  @doc """
  Whether the conversation's latest word is Clay stopping a turn the agent
  can pick up again (a status with `"resume"`), so Continue is offered.
  """
  def stopped?(entries) do
    match?(
      %{"kind" => "status"},
      entries
      |> Enum.reverse()
      |> Enum.find(&(&1["kind"] in ~w(user assistant) or resumable?(&1)))
    )
  end

  @doc "A status that stopped a turn the agent can continue."
  def resumable?(entry), do: match?(%{"kind" => "status", "resume" => true}, entry)

  @doc "A template offer that can no longer be taken up: its actions go."
  def settle(offer), do: Map.put(offer, "settled", true)

  # An offer with a message or a reply after it is settled.
  defp settle_offers(entries) do
    {entries, _said_after?} =
      entries
      |> Enum.reverse()
      |> Enum.map_reduce(false, fn
        %{"kind" => "template"} = offer, true -> {settle(offer), true}
        %{"kind" => kind} = entry, said? -> {entry, said? or kind in ~w(user assistant tool)}
        entry, said? -> {entry, said?}
      end)

    Enum.reverse(entries)
  end

  @doc "The DOM id of a chat entry in the stream."
  def dom_id(entry), do: "chat-#{entry["id"]}"

  @doc "A question the user answered with `text`."
  def answered(question, text), do: Map.merge(question, %{"answered" => true, "answer" => text})

  @doc "A question the person dismissed without answering."
  def dismissed(question), do: Map.put(question, "dismissed", true)

  @doc "A question the next turn went past without an answer."
  def passed(question), do: Map.put(question, "passed", true)

  @doc "Marks a user message that picked one of `question`'s options."
  def pick(user, question) do
    if Question.picked?(question, user["text"]), do: Map.put(user, "picked", true), else: user
  end

  @doc "Arranged entries with the running turn showing `live` (`Clay.Agent.Activity.view/1`)."
  def with_live(entries, nil), do: entries

  def with_live(entries, live) do
    case open_turn(entries) do
      nil ->
        entries

      turn ->
        Enum.map(entries, &if(&1["id"] == turn["id"], do: Map.put(turn, "live", live), else: &1))
    end
  end

  @doc "The turn still running at the end of arranged entries, or nil."
  def open_turn(entries) do
    case entries
         |> Enum.reverse()
         |> Enum.find(&(&1["kind"] == "activity" and &1["state"] == "working")) do
      %{"kind" => "activity", "state" => "working"} = turn -> turn
      _ -> nil
    end
  end

  @doc """
  The page's chat assigns from arranged entries: the running turn, when the
  agent started thinking (it is working but no tool has run since its last
  word), the newest version already shown and its card, and the option
  picked last.
  """
  def chat_state(entries, revisions, running?) do
    turn = if running?, do: open_turn(entries)
    last = entries |> Enum.reverse() |> Enum.find(&(&1["kind"] != "pad_comment"))

    %{
      turn: turn,
      last_turn:
        case entries
             |> Enum.reverse()
             |> Enum.find(
               &(&1["kind"] == "activity" or (&1["kind"] == "user" and &1["queued"] != true))
             ) do
          %{"kind" => "activity", "state" => "done"} = previous -> previous
          _ -> nil
        end,
      thinking_since: if(running? and is_nil(turn) and last, do: last["at"]),
      revision_seen:
        case revisions do
          [%{"n" => n} | _] -> n
          _ -> 0
        end,
      revision_card: entries |> Enum.reverse() |> Enum.find(&(&1["kind"] == "revision")),
      picked_answer: nil,
      last_reply: last_reply(entries)
    }
  end

  @doc """
  The latest thing the agent said, as one plain line for the sheet's peek
  detent (DESIGN.md 4.1): the first line of its newest reply, without
  markdown marks. Nil before it has said anything.
  """
  def last_reply(entries) do
    entries
    |> Enum.reverse()
    |> Enum.find_value(fn
      %{"kind" => "assistant", "text" => text} when is_binary(text) -> one_line(text)
      _ -> nil
    end)
  end

  defp one_line(text) do
    text
    |> String.split("\n", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.find("", &(&1 != ""))
    |> String.replace(~r/[*_`#>]+/, "")
    |> String.trim()
    |> case do
      "" -> nil
      line -> line
    end
  end

  @doc """
  Places `cards` (oldest first, like `Clay.Screening.gateway_stops/1`) among
  `entries` by their `"at"`, keeping the entries in their own order.
  """
  def interleave(entries, []), do: entries
  def interleave([], cards), do: cards

  def interleave([entry | rest] = entries, [card | cards] = all) do
    if is_binary(entry["at"]) and card["at"] < entry["at"],
      do: [card | interleave(entries, cards)],
      else: [entry | interleave(rest, all)]
  end

  @doc "Sets `\"review\"` on screening cards from `Clay.Screening.review_states/2`."
  def screening_reviews(entries, states) do
    Enum.map(entries, fn
      %{"kind" => "screening", "decision" => id} = entry ->
        Map.put(entry, "review", Map.get(states, id, "open"))

      entry ->
        entry
    end)
  end

  @doc """
  Whether an item draws nothing: an unqueued picked answer, a turn with no step to show,
  or a screening release (its card says so).
  """
  def hidden?(%{"kind" => "user", "picked" => true, "queued" => true}), do: false
  def hidden?(%{"kind" => "user", "picked" => true}), do: true

  def hidden?(%{"kind" => kind})
      when kind in ~w(turn_start turn_end conversation_reset message_state),
      do: true

  def hidden?(%{"kind" => "activity", "turn_id" => _}), do: false

  def hidden?(%{"kind" => "activity", "state" => "done"} = turn),
    do: Turn.steps(turn) == [] and is_nil(turn["pad"])

  def hidden?(%{"kind" => "screening_released"}), do: true
  def hidden?(%{"kind" => "pad_comment", "state" => "carried"}), do: true

  def hidden?(_entry), do: false

  ## Versions a turn saved

  @doc """
  Result cards for the versions the agent saved, oldest first, from
  `Clay.History.list/1` (newest first). Each knows the version before it
  (for Undo) and whether it is the newest.
  """
  def revision_cards([]), do: []

  def revision_cards([newest | _] = revisions) do
    revisions
    |> Enum.zip(tl(revisions) ++ [nil])
    |> Enum.filter(fn {rev, _before} -> result?(rev) end)
    |> Enum.map(fn {rev, before} ->
      revision_card(rev, before && before["n"], rev["n"] == newest["n"])
    end)
    |> Enum.reverse()
  end

  @doc "A version as a stream item."
  def revision_card(rev, before, latest?) do
    %{
      "kind" => "revision",
      "id" => "revision-#{rev["n"]}",
      "n" => rev["n"],
      "before" => before,
      "at" => rev["at"],
      "label" => revision_label(rev["label"]),
      "thumb_url" => rev["thumb_url"],
      "latest" => latest?
    }
  end

  # What a turn made, not the checkpoint taken before a change ("Before Print extras").
  defp result?(rev),
    do: rev["source"] == "agent" and not String.starts_with?(rev["label"] || "", "Before ")

  defp revision_label(label) when label in [nil, ""], do: "Saved a new version"
  defp revision_label(label), do: label |> String.trim() |> String.trim_trailing(".")

  @doc """
  The newest version the agent saved after `seen`, as a card, with the
  version before it; nil when there is none.
  """
  def new_revision(project, seen) do
    case History.list(project) do
      [%{"n" => n} = rev | rest] when n > seen ->
        if result?(rev),
          do: revision_card(rev, with([prev | _] <- rest, do: prev["n"], else: (_ -> nil)), true)

      _ ->
        nil
    end
  end

  # A card goes at the end of the turn it was saved in: before the next user message and
  # the answered questions in front of it. A version from before any message has no turn.
  defp place_revisions(entries, []), do: entries

  defp place_revisions(entries, cards) do
    users = for %{"kind" => "user", "at" => at} <- entries, at, do: usec(at)
    cards = Enum.filter(cards, fn c -> Enum.any?(users, &(&1 < usec(c["at"]))) end)
    insert_cards(entries, cards, [])
  end

  defp insert_cards(entries, [], acc), do: Enum.reverse(acc, entries)

  defp insert_cards([], cards, acc) do
    {claims, acc} = Enum.split_while(acc, &(&1["kind"] == "fit_claim"))
    Enum.reverse(claims ++ Enum.take(cards, -1) ++ acc)
  end

  defp insert_cards([%{"kind" => "user", "at" => at} = user | rest], cards, acc)
       when is_binary(at) do
    # One card per turn: the last version it saved, ahead of the turn's open
    # questions and the fit claim that version settled.
    {due, later} = Enum.split_with(cards, &(usec(&1["at"]) < usec(at)))
    {after_card, acc} = Enum.split_while(acc, &(&1["kind"] in ~w(question fit_claim)))
    insert_cards(rest, later, [user | after_card ++ Enum.take(due, -1) ++ acc])
  end

  defp insert_cards([entry | rest], cards, acc), do: insert_cards(rest, cards, [entry | acc])

  defp usec(at) do
    case DateTime.from_iso8601(to_string(at)) do
      {:ok, dt, _} -> DateTime.to_unix(dt, :microsecond)
      _ -> 0
    end
  end

  ## Entries

  attr :entry, :map, required: true
  attr :project, :any, required: true
  attr :names, :map, default: %{}, doc: "object id => name, for phrases and headlines"

  def entry(%{entry: %{"kind" => "round"}} = assigns),
    do: ClayWeb.Project.Compare.row(assigns)

  def entry(%{entry: %{"kind" => "user"}} = assigns) do
    {notes, lines} =
      (assigns.entry["text"] || "")
      |> String.split("\n")
      |> Enum.split_with(&(String.starts_with?(&1, "[Viewer snapshot ") or attached?(&1)))

    assigns =
      assign(assigns,
        body: lines |> Enum.join("\n") |> String.trim(),
        notes: Enum.map(notes, &note/1)
      )

    ~H"""
    <div :if={!hidden?(@entry)} class="kc-user" data-delivery-state={delivery_state(@entry)}>
      <div :if={!@entry["picked"] && @entry["images"] not in [nil, []]} class="kc-user-images">
        <img
          :for={img <- @entry["images"]}
          src={file_url(@project, img)}
          alt=""
          loading="lazy"
          phx-click={ClayWeb.Project.ChatPanel.view_image(file_url(@project, img), nil)}
        />
      </div>
      <%!-- pre-wrap would show the template's own line breaks and indent around the text. --%>
      <div :if={!@entry["picked"] && @body != ""} class="kc-bubble" phx-no-format>{@body}</div>
      <p :if={@entry["queued"]} class="kc-user-note">{queued_note(@entry)}</p>
      <p :for={note <- @notes} class="kc-user-note">
        <.glyph name={note.icon} class="size-3.5" /> {note.text}
      </p>
    </div>
    """
  end

  def entry(%{entry: %{"kind" => "assistant"}} = assigns) do
    ~H"""
    <div class="kc-agent md">{markdown(@entry["text"], @project)}</div>
    """
  end

  def entry(%{entry: %{"kind" => "pad_comment"}} = assigns) do
    ~H"""
    <Pad.comment :if={!hidden?(@entry)} entry={@entry} />
    """
  end

  def entry(%{entry: %{"kind" => "activity"}} = assigns) do
    ~H"""
    <Turn.line :if={!hidden?(@entry)} turn={@entry} names={@names} project={@project} />
    """
  end

  # A tool entry outside a turn (a log written before turns existed): its step alone.
  def entry(%{entry: %{"kind" => "tool"}} = assigns) do
    ~H"""
    <Turn.line turn={Turn.close(Turn.new(@entry, nil), @entry["at"])} names={@names} />
    """
  end

  # The open question is pinned above the composer; the log keeps the answered ones.
  def entry(%{entry: %{"kind" => "question"}} = assigns) do
    ~H"""
    <Question.answered question={@entry} project={@project} />
    """
  end

  def entry(%{entry: %{"kind" => "image"}} = assigns) do
    assigns =
      assign(assigns,
        url: file_url(assigns.project, assigns.entry["path"]),
        caption: assigns.entry["caption"] not in [nil, "", "render"] && assigns.entry["caption"]
      )

    ~H"""
    <figure class="kc-image">
      <button
        type="button"
        class="kc-image-hit"
        aria-label={@caption || "Open the picture"}
        phx-click={ClayWeb.Project.ChatPanel.view_image(@url, @caption)}
      >
        <img src={@url} alt={@caption || ""} loading="lazy" />
      </button>
      <figcaption :if={@caption}>
        <details phx-mounted={JS.ignore_attributes(["open"])}>
          <summary>About this picture</summary>
          <p>{@caption}</p>
        </details>
      </figcaption>
    </figure>
    """
  end

  # A turn that settled a fit claim, or changed more than the claimed part (Clay.FitClaims).
  def entry(%{entry: %{"kind" => "fit_claim"}} = assigns) do
    ~H"""
    <.notice
      tone={if @entry["tone"] == "pass", do: "pass", else: "warn"}
      icon={if @entry["tone"] == "pass", do: "hero-check-badge"}
      title={@entry["title"]}
    >
      {@entry["text"]}
    </.notice>
    """
  end

  def entry(%{entry: %{"kind" => "status", "level" => "error"}} = assigns) do
    ~H"""
    <.notice tone="fail">
      {@entry["text"]}
      <.button
        :if={
          Clay.Agent.Antigravity.Setup.available?() and
            String.contains?(@entry["text"] || "", "/settings/antigravity")
        }
        id={"antigravity-setup-#{@entry["id"]}"}
        navigate={~p"/settings/antigravity"}
        variant="plain"
        size="sm"
      >
        Set up Antigravity
      </.button>
    </.notice>
    """
  end

  # Plan usage includes a cents-rounded API equivalent. The disclosure keeps
  # its precise estimate and source, separate from billed API costs.
  def entry(%{entry: %{"kind" => "status", "usage" => %{} = usage}} = assigns)
      when not is_map_key(usage, "provider") do
    ~H"""
    <.usage_meter entry={@entry} />
    """
  end

  # Clay's draft rule refused one of the agent's tool calls (Clay.Agent.Policy).
  def entry(%{entry: %{"kind" => "denied"}} = assigns) do
    ~H"""
    <.notice id={"denied-#{@entry["id"]}"} tone="neutral" title={"Clay refused #{@entry["tool"]}"}>
      {@entry["reason"]}
    </.notice>
    """
  end

  def entry(%{entry: %{"kind" => "status", "switch" => %{} = switch}} = assigns) do
    assigns = assign(assigns, :switch, switch)

    ~H"""
    <div class="kc-switch-divider" data-switch-backend={@switch["backend"]} role="separator">
      <span class="kc-switch-line" aria-hidden="true"></span>
      <span class="kc-status kc-switch-label">{@entry["text"]}</span>
      <span class="kc-switch-line" aria-hidden="true"></span>
    </div>
    """
  end

  def entry(%{entry: %{"kind" => "status", "id" => "studio-connecting"}} = assigns) do
    ~H"""
    <p class="kc-status sr-only">Loading conversation…</p>
    """
  end

  def entry(%{entry: %{"kind" => "status"}} = assigns) do
    ~H"""
    <p class="kc-status">{@entry["text"]}</p>
    """
  end

  # A request screening stopped: why, in plain words,
  # and a way to ask a person to look when it was a mistake. `"review"` is where the
  # review stands (`Clay.Screening.review_states/2`), set by the page. A minors flag
  # can't be reviewed or released, so its card offers neither. A `"gateway"` card
  # (`Clay.Screening.gateway_stops/1`) is Clay's own work stopped partway through.
  def entry(%{entry: %{"kind" => "screening"}} = assigns) do
    entry = assigns.entry
    review = entry["review"] || "open"
    flagged = entry["flagged"] || []
    minors? = "sexual_content_involving_minors" in flagged
    state = if(review == "open" and minors?, do: "minors", else: review)

    {tone, title, body} =
      screening_copy(entry["source"] || "chat", state, entry["action"], flagged)

    assigns =
      assign(assigns,
        tone: tone,
        title: title,
        body: body,
        ask?: state == "open"
      )

    ~H"""
    <.notice
      id={"screening-#{@entry["decision"]}"}
      tone={@tone}
      icon={if @tone == "pass", do: "hero-check-circle", else: "hero-shield-exclamation"}
      title={@title}
      class="kc-screening"
    >
      <p>{@body}</p>
      <div :if={@ask?} class="kc-screening-actions">
        <.button
          id={"screening-review-#{@entry["decision"]}"}
          variant="tinted"
          size="sm"
          phx-click="screening_review"
          phx-value-decision={@entry["decision"]}
          phx-disable-with="Asking…"
        >
          Ask for a review
        </.button>
      </div>
    </.notice>
    """
  end

  # Clay talking to the agent (the turn guard): the user sees what was sent and why.
  def entry(%{entry: %{"kind" => "note"}} = assigns) do
    ~H"""
    <.notice tone="note" icon="hero-shield-check" title={@entry["text"]}>
      <ol :if={@entry["items"] not in [nil, []]} class="kc-note-items">
        <li :for={item <- @entry["items"]}>{item}</li>
      </ol>
    </.notice>
    """
  end

  # What the agent made to take away (print files, the assembly guide).
  def entry(%{entry: %{"kind" => "files"}} = assigns) do
    ~H"""
    <Cards.files_card entry={@entry} project={@project} />
    """
  end

  # A plugin run (docs/PLUGINS.md 6.1).
  def entry(%{entry: %{"kind" => "plugin"}} = assigns) do
    ~H"""
    <Cards.plugin_card entry={@entry} project={@project} names={@names} />
    """
  end

  def entry(%{entry: %{"kind" => "revision"}} = assigns) do
    ~H"""
    <Cards.revision_card entry={@entry} project={@project} />
    """
  end

  def entry(%{entry: %{"kind" => "template"}} = assigns) do
    ~H"""
    <Cards.template_card entry={@entry} />
    """
  end

  def entry(assigns), do: ~H""

  defp screening_copy("gateway", state, action, flagged) do
    case {state, action} do
      {"released", _} ->
        {"pass", "Cleared after review",
         "A person cleared it. Send a message to pick up where Clay left off."}

      {"requested", _} ->
        {"note", "Review requested",
         "We'll take a look soon. If it's cleared, Clay can pick up where it left off."}

      {"reviewed", _} ->
        {"neutral", "Reviewed, still stopped", "A person looked at this and kept Clay stopped."}

      {"minors", _} ->
        {"warn", "Clay stopped partway through",
         "The safety check flagged it as content Clay can't make."}

      {_, "block"} ->
        {"warn", "Clay stopped partway through",
         "The safety check flagged something in Clay's work#{flagged_as(flagged)}, so Clay stopped. If that's a mistake, ask a person to review it."}

      _ ->
        {"warn", "Clay paused partway through",
         "Clay couldn't finish a safety check on its work, so it paused. Ask a person to review it to pick up where it left off."}
    end
  end

  defp screening_copy(_chat, state, action, flagged) do
    case {state, action} do
      {"released", _} ->
        {"pass", "Cleared after review", "A person cleared it and sent it on to Clay."}

      {"requested", _} ->
        {"note", "Review requested",
         "We'll take a look soon. If it's cleared, Clay starts on it right here."}

      {"reviewed", _} ->
        {"neutral", "Reviewed, not sent on",
         "A person looked at this and didn't send it on to Clay. Send a different design request to keep going. Your files are unchanged."}

      {"minors", _} ->
        {"warn", "Clay didn't start on this",
         "The safety check flagged it as content Clay can't make. Send a different design request to keep going."}

      {_, "block"} ->
        {"warn", "Clay didn't start on this",
         "The safety check flagged it#{flagged_as(flagged)}. If that's a mistake, ask a person to review it."}

      _ ->
        {"warn", "This request is on hold",
         "Clay couldn't finish its safety check. Send it again in a minute, or ask a person to review it."}
    end
  end

  # Names what was asked for, never which check caught an attempt on Clay itself.
  defp flagged_as(flagged) do
    cond do
      "prohibited_weapons" in flagged -> " as a possible weapon"
      "non_cad_use" in flagged -> " as something other than designing a part"
      true -> ""
    end
  end

  defp attached?(line), do: line =~ ~r/\AAttached .+ \((STEP|mesh)\)\.\z/

  # A line written for the agent, in a few words for the person.
  defp note("[Viewer snapshot " <> rest) do
    text =
      case Regex.run(~r/selected: [a-z0-9_]+ \(([^,]+),/, rest) do
        [_, name] -> "Sent with a view of the #{name}"
        _ -> "Sent with a view of the model"
      end

    %{icon: "hero-camera-micro", text: text}
  end

  defp note(line) do
    kind = if line =~ "(STEP)", do: "a STEP file", else: "a mesh"
    %{icon: "hero-paper-clip-micro", text: "Sent with #{kind}"}
  end

  ## Helpers

  @doc """
  A project file's URL, or nil when it is missing. The `/design` catalog
  passes `%{static: prefix}` for its sample pictures.
  """
  def file_url(%{static: prefix}, rel), do: prefix <> Path.basename(rel)
  def file_url(project, rel), do: Project.url(project, Path.join(project.dir, rel))

  def download_url(%{static: _} = catalog, rel), do: file_url(catalog, rel)

  def download_url(project, rel) do
    with url when is_binary(url) <- file_url(project, rel) do
      Clay.Downloads.file_url(project, rel)
    end
  end

  @doc "A picture's URL from a path relative to the project or absolute."
  def image_url(%{static: _} = catalog, path), do: file_url(catalog, path)

  def image_url(project, path) do
    abs = if Path.type(path) == :absolute, do: path, else: Path.join(project.dir, path)
    Project.url(project, abs)
  end

  @doc "The thumbnail of version `n`, or nil."
  def revision_thumb(%{static: _}, _n), do: nil

  def revision_thumb(project, n) when is_integer(n) do
    dir = String.pad_leading(Integer.to_string(n), 4, "0")
    Project.url(project, Path.join([History.dir(project), dir, "thumb.png"]))
  end

  def revision_thumb(_project, _n), do: nil

  defp markdown(text, project) do
    ClayWeb.Markdown.render(text, &project_links(&1, project))
  end

  # Agents link files by their path on the Mac ("[print file](~/.../x.3mf)"), a dead
  # link on the phone. Project links use the authorized download route.
  defp project_links(html, %{static: _}), do: html

  defp project_links(html, project) do
    Regex.replace(~r/href="([^"]+)"/, html, fn whole, href ->
      case project_file(href, project) do
        nil ->
          whole

        abs ->
          url =
            Clay.Downloads.file_url(project, Path.relative_to(abs, project.dir))
            |> Phoenix.HTML.html_escape()
            |> Phoenix.HTML.safe_to_string()

          ~s(href="#{url}" target="_blank")
      end
    end)
  end

  defp project_file(href, project) do
    path = href |> String.replace_prefix("file://", "") |> URI.decode()

    abs =
      cond do
        String.contains?(path, ["://", ".."]) or String.starts_with?(path, "#") -> nil
        Path.type(path) == :absolute -> path
        true -> Path.join(project.dir, path)
      end

    if abs && String.starts_with?(abs, project.dir <> "/") && File.regular?(abs), do: abs
  end

  attr :entry, :map, required: true

  def usage_meter(assigns) do
    usage = assigns.entry["usage"]

    assigns =
      assign(assigns,
        line: Clay.Agent.Usage.summary(usage),
        detail: Clay.Agent.Usage.line(usage),
        estimate: Clay.Agent.Usage.estimate(usage)
      )

    ~H"""
    <div id={"usage-#{@entry["id"]}"} class="kc-usage">
      <p class="kc-status">{@line}</p>
      <details id={"usage-estimate-#{@entry["id"]}"} class="kc-usage-estimate">
        <summary>
          {if @estimate, do: elem(@estimate, 0), else: "Usage details"}
          <.glyph name="hero-chevron-down-micro" class="kc-chev size-3.5" />
        </summary>
        <p>{@detail}</p>
        <p :if={@estimate}>{elem(@estimate, 1)}</p>
      </details>
    </div>
    """
  end

  @doc "Applies a durable `message_state` event to a user chat entry."
  def apply_message_state(entry, %{"state" => state} = change) do
    entry =
      case change["text"] do
        text when is_binary(text) -> Map.put(entry, "text", text)
        _ -> entry
      end

    case state do
      "accepted" ->
        entry
        |> Map.put("delivery_state", "accepted")
        |> Map.put("steered", true)

      "started_next_turn" ->
        entry
        |> Map.put("delivery_state", "started_next_turn")
        |> Map.put("received", true)

      other when other in ~w(queued sending declined cancelled) ->
        entry
        |> Map.put("delivery_state", other)
        |> Map.delete("steered")

      _ ->
        entry
    end
  end

  def apply_message_state(entry, _change), do: entry

  @doc "Canonical delivery state for a queued user entry."
  def delivery_state(%{"received" => true}), do: "started_next_turn"

  def delivery_state(%{"delivery_state" => state})
      when state in ~w(queued sending accepted declined cancelled started_next_turn),
      do: state

  def delivery_state(%{"steered" => true}), do: "accepted"
  def delivery_state(%{"queued" => true}), do: "queued"
  def delivery_state(_entry), do: nil

  defp queued_note(entry) do
    case delivery_state(entry) do
      "started_next_turn" -> "Started next turn"
      "accepted" -> "Sent to the running turn"
      "sending" -> "Sending to the running turn…"
      "declined" -> "Not taken by the running turn · queued"
      "cancelled" -> "Cancelled"
      _ -> "Queued for the next turn"
    end
  end
end
