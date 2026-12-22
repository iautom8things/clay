defmodule ClayWeb.Project.Live.Conversation do
  @moduledoc false
  import Phoenix.Component
  import Phoenix.LiveView
  use Phoenix.VerifiedRoutes, endpoint: ClayWeb.Endpoint, router: ClayWeb.Router
  import ClayWeb.Chat.Turn, only: [is_member: 1]
  alias Clay.Agent
  alias Clay.Chat
  alias Clay.Project
  alias Clay.Projects
  alias Clay.Workpad.Comments
  alias Clay.Workpad.Drafts
  alias Clay.Agent.Backend
  alias ClayWeb.ChatComponents
  alias ClayWeb.ChatOnly
  alias ClayWeb.Project.Compare
  alias ClayWeb.Project.Comparison
  alias ClayWeb.Project.Live.Feeds
  alias ClayWeb.Project.Live.Checks
  alias ClayWeb.Project.Live.Editing
  alias ClayWeb.Project.Live.HeldRequest
  alias ClayWeb.Project.Live.Media
  alias ClayWeb.Project.Live.Shared
  alias ClayWeb.ProjectLive
  require Logger

  def init(socket) do
    assign(socket,
      codex_catalog_revision: 0,
      running_choice: nil,
      agent_switch_pending: false,
      trailing_switch_entry: nil,
      composer: to_form(%{"text" => ""}),
      send_when_attached: nil,
      turn_stream_at: nil,
      turn_stream_pending: nil,
      turn_stream_timer: nil,
      draft_buffer: [],
      draft_flush_timer: nil,
      pad: nil,
      queued_messages: %{},
      pending_queue: [],
      editing_queued_id: nil,
      edit_queued_form: to_form(%{"text" => ""}, as: :queued),
      pad_comment_form: to_form(%{"text" => ""}, as: :comment),
      pad_comment_status: nil,
      pad_comment_error: nil
    )
    # A remote capture survives code reloads, which a stream's anonymous dom_id doesn't.
    |> stream_configure(:chat, dom_id: &ChatComponents.dom_id/1)
    |> stream_configure(:pad_items, dom_id: &"pad-item-#{&1["id"]}")
    |> stream(:pad_items, [])
    |> attach_hook(:conversation_pages, :handle_event, &page_event/3)
    |> attach_hook(:turn_stream_flush, :handle_info, fn
      {:turn_stream_flush, token}, socket -> {:halt, flush_turn(socket, token)}
      _, socket -> {:cont, socket}
    end)
  end

  def refresh_choice(socket) do
    key = {socket.assigns.project, socket.assigns.codex_catalog_revision}

    if socket.assigns[:agent_choice_key] == key do
      socket
    else
      assign(socket,
        agent_choice_key: key,
        agent_choice_data: ClayWeb.Project.Header.choice_data(socket.assigns.project)
      )
    end
  end

  def load(socket) do
    project = socket.assigns.project

    if connected?(socket) do
      Chat.subscribe(project.id)
      Phoenix.PubSub.subscribe(Clay.PubSub, "project_metadata:#{project.id}")
      Phoenix.PubSub.subscribe(Clay.PubSub, "codex:account")
      Phoenix.PubSub.subscribe(Clay.PubSub, "agent:catalog")
    end

    agent = Agent.last_status(project.id)
    running? = agent in [:running, :stopping]
    running_choice = if running?, do: Agent.running_choice(project.id)
    socket = assign(socket, running_choice: running_choice)

    if connected?(socket) and not running? and is_nil(project.parent_id) do
      Clay.Agent.Namer.name(project, Backend.for(project.agent_backend), nil)
      if project.move_folder, do: Agent.follow_title(project.id)
    end

    socket = socket |> refresh_choice() |> HeldRequest.load()
    if connected?(socket), do: refresh(socket, running?), else: empty(socket, agent)
  end

  def refresh(socket),
    do: refresh(socket, Agent.last_status(socket.assigns.project.id) in [:running, :stopping])

  defp refresh(socket, running?) do
    project = socket.assigns.project
    revisions = recent_revisions(project)
    page = Chat.conversation_page(project)
    comments = resolved_pad_comments(project)

    pad_comments =
      comments
      |> Map.values()
      |> Enum.filter(&(&1["state"] in ~w(waiting next)))
      |> Map.new(fn comment ->
        comment =
          if not running? and comment["state"] == "waiting",
            do: Map.put(comment, "state", "next"),
            else: comment

        {comment["id"], comment}
      end)

    {history, open_question} =
      page.entries
      |> with_pad_receipts(comments)
      |> with_open_pad_comments(pad_comments)
      |> with_screening_reviews(project)
      |> ChatComponents.interleave(Clay.Screening.gateway_stops(Project.key(project)))
      |> ChatComponents.arrange(
        running: running?,
        revisions: revisions
      )

    activity = if running?, do: Agent.activity(project.id)
    history = ChatComponents.with_live(history, activity)
    history = Enum.map(history, &Compare.entry(&1, project))

    if connected?(socket), do: schedule_thinking(activity)

    socket
    |> assign(
      queued_messages:
        Map.new(
          for e <- history,
              e["kind"] == "user" and e["queued"] == true and
                ChatComponents.delivery_state(e) in ~w(queued sending declined),
              do: {e["id"], e}
        ),
      pending_queue: Agent.pending_queue(project.id),
      editing_queued_id: nil,
      conversation_before: page.before,
      conversation_after: List.first(page.entries),
      conversation_older?: page.older?,
      draft: Chat.draft(project),
      agent: Agent.last_status(project.id),
      activity: activity,
      agent_since: running_since(history, running?),
      open_question: open_question,
      template_offer: ChatComponents.open_offer(history),
      stopped: ChatComponents.stopped?(history),
      screening_cards:
        Map.new(for(%{"kind" => "screening"} = e <- history, do: {e["decision"], e})),
      pad_comments: pad_comments
    )
    |> then(fn socket ->
      if Map.has_key?(socket.assigns, :compare_form),
        do: socket,
        else:
          Comparison.put_round(
            socket,
            Compare.initial(project, socket.assigns.current_scope, history)
          )
    end)
    |> Comparison.refresh()
    |> stream(:chat, history, reset: true)
    |> assign(ChatComponents.chat_state(history, revisions, running?))
    |> assign(
      trailing_switch_entry:
        case List.last(history) do
          entry -> if ChatComponents.agent_switch?(entry), do: entry, else: nil
        end
    )
    |> push_event("chat:page", %{older: page.older?})
  end

  defp empty(socket, agent) do
    socket
    |> assign(
      draft: "",
      agent: agent,
      activity: nil,
      agent_since: nil,
      open_question: nil,
      template_offer: nil,
      stopped: false,
      screening_cards: %{},
      pad_comments: %{},
      conversation_before: nil,
      conversation_after: nil,
      conversation_older?: false
    )
    |> Comparison.put_round(
      Compare.initial(socket.assigns.project, socket.assigns.current_scope, [])
    )
    |> stream(:chat, [%{"id" => "studio-connecting", "kind" => "status", "text" => "Connecting…"}])
    |> assign(ChatComponents.chat_state([], [], false))
  end

  # The index remains lazy. Only the current revision and its Undo predecessor are
  # needed beside the newest turn. Opening History uses Editing.load_history/1.
  defp recent_revisions(project) do
    Clay.History.dir(project)
    |> File.ls()
    |> case do
      {:ok, names} ->
        names
        |> Enum.flat_map(fn name ->
          case Integer.parse(name) do
            {n, ""} -> [n]
            _ -> []
          end
        end)
        |> Enum.sort(:desc)
        |> Enum.take(2)
        |> Enum.map(&Clay.History.get(project, &1))
        |> Enum.reject(&is_nil/1)

      _ ->
        []
    end
  end

  defp page_event("chat_older", _, socket) do
    if socket.assigns.conversation_older? do
      page = Chat.conversation_page(socket.assigns.project, socket.assigns.conversation_before)

      after_entry = socket.assigns.conversation_after
      context = if after_entry, do: [after_entry], else: []

      {entries, _} =
        (page.entries ++ context)
        |> with_pad_receipts(resolved_pad_comments(socket.assigns.project))
        |> with_screening_reviews(socket.assigns.project)
        |> ChatComponents.arrange(revisions: Clay.History.list(socket.assigns.project))

      {boundary, entries} =
        Enum.split_with(entries, &(after_entry && &1["id"] == after_entry["id"]))

      first_at =
        case page.entries do
          [entry | _] -> entry["at"]
          [] -> nil
        end

      entries =
        Enum.reject(entries, fn entry ->
          entry["kind"] == "revision" and
            ((first_at && entry["at"] < first_at) or
               (after_entry && entry["at"] >= after_entry["at"]))
        end)

      # The following user answers any question at the older page's edge. Patch
      # that existing row in place rather than dropping the answered question.
      socket = Enum.reduce(boundary, socket, &stream_insert(&2, :chat, &1))

      socket =
        Enum.reduce(Enum.reverse(entries), socket, fn entry, socket ->
          stream_insert(socket, :chat, Compare.entry(entry, socket.assigns.project), at: 0)
        end)

      {:halt,
       socket
       |> assign(
         conversation_before: page.before,
         conversation_after: List.first(page.entries),
         conversation_older?: page.older?
       )
       |> push_event("chat:page", %{older: page.older?})}
    else
      {:halt, push_event(socket, "chat:page", %{older: false})}
    end
  end

  defp page_event(_, _, socket), do: {:cont, socket}

  def handle_project_event("allowance_cancel", _, socket),
    do: {:noreply, assign(socket, allowance_pending: nil, allowance_estimate: nil)}

  def handle_project_event("allowance_confirm", _, socket) do
    case socket.assigns.allowance_pending do
      {event, params} ->
        socket =
          assign(socket,
            allowance_pending: nil,
            allowance_estimate: nil,
            allowance_confirmed: true
          )

        case ProjectLive.area_event(event, params, socket) do
          {:halt, socket} -> {:noreply, socket}
          {:cont, socket} -> ProjectLive.confirm_area_allowance(event, params, socket)
        end

      nil ->
        {:noreply, socket}
    end
  end

  def handle_project_event(
        "allowance_continue",
        _,
        %{assigns: %{allowance_pause: nil}} = socket
      ),
      do: {:noreply, socket}

  def handle_project_event("allowance_continue", _, socket) do
    case Agent.continue(socket.assigns.project.id) do
      :ok ->
        {:noreply,
         assign(socket,
           allowance_pause: nil,
           allowance: Clay.Allowance.snapshot(socket.assigns.current_scope)
         )}

      _ ->
        {:noreply,
         socket
         |> assign(allowance: Clay.Allowance.snapshot(socket.assigns.current_scope))
         |> put_flash(:error, "Couldn't continue. Check your allowance or try saving again.")}
    end
  end

  def handle_project_event("pad_open", %{"area" => id} = params, socket)
      when not is_map_key(params, "first") do
    with {:ok, _} <- Drafts.get(socket.assigns.project, id) do
      items = Chat.area_items(socket.assigns.project, id, 200)
      selected = Enum.find(items, &(&1["id"] == params["item"])) || List.last(items)

      pad = %{
        turn: nil,
        first: nil,
        last: nil,
        selected: selected,
        view: id,
        areas: []
      }

      {:noreply,
       socket
       |> assign(
         pad:
           pad
           |> Map.put(:comments, detail_comments(socket.assigns.project, selected))
           |> Map.put(:questions, detail_questions(socket.assigns.project, selected)),
         pad_comment_status: nil
       )
       |> stream(:pad_items, Enum.reverse(items), reset: true)}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_project_event("pad_open", %{"first" => first, "last" => last} = params, socket) do
    items = Chat.pad_items(socket.assigns.project, first, last)
    areas = pad_areas(items)
    view = if areas == [], do: :turn, else: :all

    view =
      if is_binary(params["area"]) and Enum.any?(items, &(&1["area_id"] == params["area"])),
        do: params["area"],
        else: view

    items =
      if is_binary(view),
        do: Chat.area_items(socket.assigns.project, view, 200),
        else: items

    selected = Enum.find(items, &(&1["id"] == params["item"])) || List.last(items)

    pad = %{
      turn: params["turn"],
      first: first,
      last: last,
      selected: selected,
      view: view,
      areas: areas
    }

    {:noreply,
     socket
     |> assign(
       pad:
         pad
         |> Map.put(:comments, detail_comments(socket.assigns.project, selected))
         |> Map.put(:questions, detail_questions(socket.assigns.project, selected)),
       pad_comment_status: nil
     )
     |> stream(:pad_items, Enum.reverse(items), reset: true)}
  end

  def handle_project_event("pad_view", %{"view" => view}, socket) do
    with %{areas: [_ | _]} = pad <- socket.assigns.pad,
         true <- view == "all" or Enum.any?(pad.areas, &(&1["id"] == view)) do
      items =
        if view == "all",
          do: Chat.pad_items(socket.assigns.project, pad.first, pad.last),
          else: Chat.area_items(socket.assigns.project, view, 200)

      {:noreply,
       socket
       |> assign(
         pad:
           pad
           |> Map.merge(%{
             view: if(view == "all", do: :all, else: view),
             selected: List.last(items)
           })
           |> Map.put(:comments, detail_comments(socket.assigns.project, List.last(items)))
       )
       |> stream(:pad_items, Enum.reverse(items), reset: true)}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_project_event("pad_pick", %{"item" => id}, socket) do
    with pad when not is_nil(pad) <- socket.assigns.pad,
         item when not is_nil(item) <- Chat.pad_item(socket.assigns.project, id),
         true <- not is_binary(pad.view) or item["area_id"] == pad.view do
      socket = if pad.selected, do: stream_insert(socket, :pad_items, pad.selected), else: socket

      {:noreply,
       socket
       |> assign(
         pad:
           Map.merge(pad, %{
             selected: item,
             comments: detail_comments(socket.assigns.project, item)
           }),
         pad_comment_status: nil
       )
       |> stream_insert(:pad_items, item)}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_project_event("pad_close", _, socket),
    do:
      {:noreply,
       socket |> assign(pad: nil, pad_comment_status: nil) |> stream(:pad_items, [], reset: true)}

  def handle_project_event("pad_comment", %{"pin_action" => "mount"} = params, socket) do
    if Clay.Hosted.enabled?() do
      {:reply, %{error: pad_comment_error(:unavailable)}, socket}
    else
      socket = ensure_pin_upload(socket)
      comments = socket.assigns.project |> Chat.pad_comment_history() |> Comments.fold()

      {pending, terminal} =
        comments
        |> Enum.filter(&is_map(&1["pin"]))
        |> Enum.split_with(&(&1["state"] in ~w(waiting next)))

      recovering =
        Enum.filter(terminal, fn comment ->
          get_in(comment, ["pin", "client_id"]) == params["pin_client_id"]
        end)

      {:reply,
       %{
         upload: pin_upload_config(socket),
         comments: Enum.uniq_by(Enum.take(terminal, -50) ++ pending ++ recovering, & &1["id"])
       }, socket}
    end
  end

  def handle_project_event("pad_comment", %{"pin" => pin, "comment" => %{"text" => text}}, socket) do
    result =
      with :ok <-
             Clay.Authz.authorize(socket.assigns.current_scope, :write, socket.assigns.project),
           {:ok, _} <- Comments.pin(socket.assigns.current_scope, socket.assigns.project, pin) do
        Agent.comment(socket.assigns.project.id, Map.put(pin, "kind", "pin"), text)
      end

    case result do
      {:ok, :sent} -> {:reply, %{sent: true}, socket}
      {:ok, entry} -> {:reply, %{comment: entry}, socket}
      {:error, reason} -> {:reply, %{error: pad_comment_error(reason)}, socket}
    end
  end

  def handle_project_event("pad_comment", %{"_target" => _} = params, socket) do
    {:noreply,
     assign(socket,
       pad_comment_form: to_form(%{"text" => pad_comment_text(params, socket)}, as: :comment),
       pad_comment_error: nil
     )}
  end

  def handle_project_event("pad_comment", params, socket) do
    text = pad_comment_text(params, socket)
    socket = assign(socket, pad_comment_form: to_form(%{"text" => text}, as: :comment))

    result =
      cond do
        not match?(%{"comment" => %{"text" => value}} when is_binary(value), params) ->
          {:error, "Write your comment as text."}

        socket.assigns.agent not in [:running, :stopping] and
            ProjectLive.chatgpt_sign_in_required?() ->
          {:error, ProjectLive.chatgpt_sign_in_error()}

        socket.assigns.pad && socket.assigns.pad.selected ->
          Agent.comment(socket.assigns.project.id, socket.assigns.pad.selected["id"], text)

        true ->
          {:error, "Choose a picture or note in this project first."}
      end

    case result do
      {:ok, :sent} ->
        {:noreply,
         socket
         |> assign(
           pad: nil,
           pad_comment_form: to_form(%{"text" => ""}, as: :comment),
           pad_comment_status: nil,
           pad_comment_error: nil
         )
         |> stream(:pad_items, [], reset: true)
         |> push_event("chat:bottom", %{})}

      {:ok, comment} ->
        {:noreply,
         assign(socket,
           pad_comment_form: to_form(%{"text" => ""}, as: :comment),
           pad_comment_status: comment,
           pad_comment_error: nil
         )}

      {:error, reason} ->
        error = pad_comment_error(reason)

        socket =
          if reason in [:read_only, :insufficient_credits, :allowance_paused],
            do: assign(socket, allowance_stale: true),
            else: socket

        {:noreply, socket |> assign(pad_comment_error: error) |> put_flash(:error, error)}
    end
  end

  def handle_project_event("send", %{"text" => text} = params, socket) do
    text = String.trim(text)

    cond do
      # It sends by itself once the files are up.
      HeldRequest.uploading?(socket) ->
        {:noreply, socket}

      HeldRequest.take(socket) == :ok ->
        send_text(text, params, socket)

      text == socket.assigns.held.text ->
        {:noreply, socket |> HeldRequest.cancel_uploads() |> sent()}

      true ->
        send_text(text, params, HeldRequest.clear(socket))
    end
  end

  # A request from the make bar brings its files along; it sends once they are all up.
  def handle_project_event(
        "send_when_attached",
        %{"text" => text, "count" => count} = params,
        socket
      )
      when is_binary(text) and is_integer(count) and count > 0 do
    held = socket.assigns.held

    # An earlier page already sent this one.
    if is_binary(params["request"]) and (is_nil(held) or held.id != params["request"]) do
      {:noreply, socket}
    else
      {:noreply,
       socket
       |> assign(composer: to_form(%{"text" => text}), send_when_attached: count)
       |> HeldRequest.put_state(:sending)
       |> Media.send_if_attached()}
    end
  end

  def handle_project_event(event, params, socket)
      when event in ~w(held_retry held_send held_missing),
      do: HeldRequest.event(event, params, socket)

  def handle_project_event("answer", %{"proposal" => _} = params, socket),
    do: {:noreply, Comparison.event("compare_answer", params, socket)}

  # The card turns into its answered form right away, so a second tap can't send twice.
  def handle_project_event("answer", %{"answer" => answer}, socket) do
    case socket.assigns.open_question do
      nil ->
        {:noreply, socket}

      q ->
        Agent.send_message(socket.assigns.project.id, answer, [], Feeds.area_context(socket))

        # The answered row stands in for the reply bubble that follows.
        {:noreply,
         socket
         |> stream_insert(:chat, ChatComponents.answered(q, answer))
         |> assign(
           open_question: nil,
           picked_answer: answer,
           thinking_since: socket.assigns.thinking_since || now_iso()
         )
         |> Feeds.publish()}
    end
  end

  # Dismiss closes the card unanswered here at once; other tabs close it on the entry.
  def handle_project_event("dismiss_question", %{"question" => id}, socket) do
    case socket.assigns.open_question do
      %{"id" => ^id} = q ->
        Chat.append(socket.assigns.project, :question_dismissed, question: id)
        {:noreply, close_question(socket, ChatComponents.dismissed(q))}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_project_event("quick", %{"prompt" => prompt}, socket) do
    Agent.send_message(socket.assigns.project.id, prompt, [], Feeds.area_context(socket))

    {:noreply,
     assign(socket, tab: "chat", thinking_since: socket.assigns.thinking_since || now_iso())}
  end

  def handle_project_event("stop", _, socket) do
    Agent.stop_turn(socket.assigns.project.id)
    {:noreply, assign(socket, agent: :stopping)}
  end

  def handle_project_event("queue_edit", %{"id" => id}, socket) when is_binary(id) do
    case Enum.find(socket.assigns.pending_queue, &(&1.id == id and &1.state != :sending)) do
      nil ->
        {:noreply, Shared.show_toast(socket, "That message is no longer queued")}

      item ->
        {:noreply,
         assign(socket,
           editing_queued_id: id,
           edit_queued_form: to_form(%{"text" => item.text}, as: :queued)
         )}
    end
  end

  def handle_project_event("queue_cancel_edit", _params, socket) do
    {:noreply, assign(socket, editing_queued_id: nil)}
  end

  def handle_project_event("queue_save", %{"message_id" => id, "text" => text}, socket)
      when is_binary(id) and is_binary(text) do
    case Agent.edit_queued(socket.assigns.project.id, id, text) do
      {:ok, _item} ->
        {:noreply, assign(socket, editing_queued_id: nil)}

      {:error, :empty} ->
        {:noreply, Shared.show_toast(socket, "Message can't be empty")}

      {:error, _} ->
        {:noreply,
         socket
         |> assign(editing_queued_id: nil)
         |> Shared.show_toast("That message is no longer queued")}
    end
  end

  def handle_project_event("queue_cancel", %{"id" => id}, socket) when is_binary(id) do
    case Agent.cancel_queued(socket.assigns.project.id, id) do
      {:ok, _text} ->
        editing =
          if socket.assigns.editing_queued_id == id,
            do: nil,
            else: socket.assigns.editing_queued_id

        {:noreply, assign(socket, editing_queued_id: editing)}

      {:error, _} ->
        {:noreply, Shared.show_toast(socket, "That message is no longer queued")}
    end
  end

  def handle_project_event("queue_steer", %{"id" => id}, socket) when is_binary(id) do
    case Agent.steer_queued(socket.assigns.project.id, id) do
      :ok ->
        {:noreply, assign(socket, editing_queued_id: nil)}

      {:error, :unavailable} ->
        {:noreply, Shared.show_toast(socket, "This turn can't take mid-turn steering")}

      {:error, _} ->
        {:noreply, Shared.show_toast(socket, "That message is no longer queued")}
    end
  end

  def handle_project_event("queue_send_now", %{"id" => id}, socket) when is_binary(id) do
    case Agent.send_queued_now(socket.assigns.project.id, id) do
      :ok ->
        {:noreply,
         assign(socket,
           editing_queued_id: nil,
           thinking_since: socket.assigns.thinking_since || now_iso()
         )}

      {:error, reason} when reason in [:read_only, :insufficient_credits, :allowance_paused] ->
        {:noreply, put_flash(socket, :error, decline_error(reason))}

      {:error, _} ->
        {:noreply, Shared.show_toast(socket, "That message is no longer queued")}
    end
  end

  def handle_project_event("backend", %{"backend" => name}, socket) do
    project = Projects.get!(socket.assigns.project.id)

    cond do
      ChatOnly.on?() or name not in Backend.names() ->
        {:noreply, socket}

      project.agent_backend == name ->
        {:noreply, socket |> Shared.put_project(project) |> refresh_choice()}

      true ->
        project = Projects.update(project, agent_backend: name)
        agent_switched(socket, project)
    end
  end

  def handle_project_event("agent_model", %{"model" => model}, socket) do
    choice = Agent.Catalog.choice(Projects.get!(socket.assigns.project.id))
    effort = if model == choice.model, do: choice.effort
    set_agent_choice(socket, model, effort)
  end

  def handle_project_event("agent_effort", %{"effort" => effort}, socket) do
    choice = Agent.Catalog.choice(Projects.get!(socket.assigns.project.id))
    set_agent_choice(socket, choice.model, effort)
  end

  def handle_project_event("agent_switch_next", _params, socket) do
    {:noreply,
     socket
     |> assign(agent_switch_pending: false)
     |> Shared.show_toast("Switch applies on the next turn")}
  end

  def handle_project_event("agent_switch_interrupt", _params, socket) do
    Agent.stop_turn(socket.assigns.project.id)

    {:noreply,
     socket
     |> assign(agent: :stopping, agent_switch_pending: false)
     |> Shared.show_toast("Stopping current turn to switch agent")}
  end

  def handle_project_event(event, _params, socket) when event in ~w(agent_model agent_effort),
    do: {:noreply, Shared.show_toast(socket, "Choose a model and effort from the list.")}

  def handle_project_event("reset_chat", _, socket) do
    Agent.reset(socket.assigns.project.id)
    {:noreply, Shared.show_toast(socket, "Started a new conversation")}
  end

  # A template the router offered (Clay.TemplateRouter): Add opens on it, picked.
  def handle_project_event("template_use", %{"name" => name}, socket) do
    {:noreply, socket} = Shared.handle_project_event("sheet", %{"sheet" => "add"}, socket)

    pick = if Enum.any?(socket.assigns.templates, &(&1["name"] == name)), do: name
    if pick, do: Clay.TemplateRouter.answered(:used, pick)

    {:noreply, assign(socket, add_mode: "part", template_pick: pick)}
  end

  def handle_project_event("template_decline", %{"id" => id}, socket) do
    case Agent.decline_template(socket.assigns.project.id, id) do
      :ok ->
        socket = settle_offer(socket, id)
        {:noreply, assign(socket, thinking_since: socket.assigns.thinking_since || now_iso())}

      {:error, :settled} ->
        {:noreply, settle_offer(socket, id)}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, decline_error(reason))}
    end
  end

  # A request screening stopped, which the person says was a mistake (Clay.Screening).
  # The card then shows where the review stands, whether or not asking was allowed.
  def handle_project_event("screening_review", %{"decision" => id}, socket) do
    with {id, ""} <- Integer.parse(id),
         %{} = card <- socket.assigns.screening_cards[id] do
      key = Project.key(socket.assigns.project)
      _ = Clay.Screening.request_review(key, id)
      review = Map.get(Clay.Screening.review_states(key, [id]), id, "open")
      {:noreply, put_screening_card(socket, Map.put(card, "review", review))}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_project_event(event, _params, socket) do
    Logger.warning("unhandled Conversation event #{inspect(event)}")
    {:noreply, socket}
  end

  defp set_agent_choice(socket, model, effort) do
    project =
      case Projects.get(socket.assigns.project.id) do
        {:ok, fresh} -> fresh
        _ -> socket.assigns.project
      end

    backend = project.agent_backend

    with false <- ChatOnly.on?(),
         {:ok, values} <- Agent.Catalog.validate(backend, model, effort) do
      if values == Map.get(project.agent_settings, backend, %{}) do
        {:noreply, socket |> Shared.put_project(project) |> refresh_choice()}
      else
        settings = Map.put(project.agent_settings, backend, values)
        agent_switched(socket, Projects.update(project, agent_settings: settings))
      end
    else
      {:error, message} ->
        {:noreply, socket |> Shared.put_project(project) |> Shared.show_toast(message)}

      _ ->
        {:noreply, socket}
    end
  end

  defp agent_switched(socket, project) do
    choice =
      Agent.Catalog.effective_choice(
        project,
        project.agent_backend,
        project.agent_sessions[project.agent_backend]
      )

    label = Agent.Catalog.label(project.agent_backend, choice.model, choice.effort)
    running? = socket.assigns.agent in [:running, :stopping]

    next =
      if running?,
        do: " It takes effect on the next turn.",
        else: ""

    Chat.append(project, :status,
      text: "Switched the agent to #{label}." <> next,
      level: "info",
      switch: %{
        "backend" => project.agent_backend,
        "model" => choice.model,
        "effort" => choice.effort,
        "label" => label,
        "next_turn" => running?
      }
    )

    Chat.broadcast(Project.key(project), {:project, :agent_changed})

    {:noreply,
     socket
     |> Shared.put_project(project)
     |> assign(agent_switch_pending: running?)
     |> refresh_choice()}
  end

  # ---- pubsub --------------------------------------------------------------

  # The open question is pinned above the composer; it joins the log once it's answered, or
  # replaced by another question. Each run of tool calls is one turn, updated in place; the
  # next thing the agent says (or the user's next message) ends it.
  def info({:chat, %{"kind" => "screening_released", "decision" => id}}, socket) do
    case socket.assigns.screening_cards[id] do
      nil -> {:noreply, socket}
      card -> {:noreply, put_screening_card(socket, Map.put(card, "review", "released"))}
    end
  end

  def info({:chat, %{"kind" => "screening"} = entry}, socket) do
    socket = socket |> close_turn(entry["at"]) |> put_screening_card(entry)
    {:noreply, push_event(socket, "chat:bottom", %{})}
  end

  # The gateway stopped one of this project's sessions, or the operator released one.
  def info({:runner_wakeup, "gateway_screening"}, socket) do
    known = socket.assigns.screening_cards

    cards =
      socket.assigns.project
      |> Project.key()
      |> Clay.Screening.gateway_stops()
      |> Enum.reject(&(known[&1["decision"]] == &1))

    socket = Enum.reduce(cards, socket, &put_screening_card(&2, &1))

    if Enum.any?(cards, &(not Map.has_key?(known, &1["decision"]))),
      do: {:noreply, push_event(socket, "chat:bottom", %{})},
      else: {:noreply, socket}
  end

  def info({:chat, %{"kind" => "pad_comment"} = entry}, socket) do
    case Comments.fold([entry]) do
      [comment] ->
        {:noreply, socket |> put_pad_comment(comment) |> push_event("chat:bottom", %{})}

      [] ->
        {:noreply, socket}
    end
  end

  def info({:chat, %{"kind" => "pad_comment_state"} = change}, socket) do
    with %{} = current <- socket.assigns.pad_comments[change["comment"]],
         [comment] when comment != current <- Comments.fold([current, change]) do
      {:noreply, put_pad_comment(socket, comment)}
    else
      _ -> {:noreply, socket}
    end
  end

  def info({:chat, %{"kind" => "message_state", "message" => id} = change}, socket)
      when is_binary(id) do
    case socket.assigns.queued_messages[id] do
      nil ->
        {:noreply, socket}

      user ->
        updated = ChatComponents.apply_message_state(user, change)

        queued_messages =
          if ChatComponents.delivery_state(updated) in ~w(queued sending declined),
            do: Map.put(socket.assigns.queued_messages, id, updated),
            else: Map.delete(socket.assigns.queued_messages, id)

        {:noreply,
         socket
         |> stream_insert(:chat, updated)
         |> assign(:queued_messages, queued_messages)}
    end
  end

  def info({:agent_queue, queue}, socket) do
    editing_id =
      if socket.assigns.editing_queued_id &&
           Enum.any?(queue, &(&1.id == socket.assigns.editing_queued_id and &1.state != :sending)),
         do: socket.assigns.editing_queued_id,
         else: nil

    {:noreply, assign(socket, pending_queue: queue, editing_queued_id: editing_id)}
  end

  def info({:chat, %{"kind" => "question_dismissed", "question" => id}}, socket) do
    case socket.assigns.open_question do
      %{"id" => ^id} = q -> {:noreply, close_question(socket, ChatComponents.dismissed(q))}
      _ -> {:noreply, socket}
    end
  end

  def info({:chat, entry}, socket) do
    entry = Compare.entry(entry, socket.assigns.project)
    socket = settle_offer(socket, entry)
    open = socket.assigns.open_question

    socket =
      case entry["kind"] do
        # The next turn goes past a question nobody answered.
        "turn_start" ->
          socket = if open, do: close_question(socket, ChatComponents.passed(open)), else: socket

          socket =
            Enum.reduce(entry["requests"] || [], socket, fn id, socket ->
              case socket.assigns.queued_messages[id] do
                nil ->
                  socket

                user ->
                  updated =
                    Map.merge(user, %{"received" => true, "delivery_state" => "started_next_turn"})

                  socket
                  |> stream_insert(:chat, updated)
                  |> assign(:queued_messages, Map.delete(socket.assigns.queued_messages, id))
              end
            end)

          turn = ClayWeb.Chat.Turn.start(entry)

          socket
          |> close_turn(entry["at"])
          |> cancel_turn_stream()
          |> stream_insert(:chat, turn)
          |> assign(turn_stream_at: System.monotonic_time(:millisecond))
          |> assign(turn: turn, last_turn: nil, thinking_since: nil, trailing_switch_entry: nil)
          |> Feeds.turn(entry["id"])

        "turn_end" ->
          socket =
            case socket.assigns.turn do
              %{"turn_id" => id} when id == :erlang.map_get("turn_id", entry) ->
                close_turn(socket, entry["at"])

              _ ->
                socket
            end

          case socket.assigns.last_turn do
            %{"turn_id" => id} = turn when id == :erlang.map_get("turn_id", entry) ->
              turn = Map.put(turn, "complete", true)
              socket |> stream_insert(:chat, turn) |> assign(last_turn: turn)

            _ ->
              socket
          end

        "status" when is_map_key(entry, "usage") or is_map_key(entry, "pending_drafts") ->
          target =
            case entry["turn_id"] do
              tid when is_binary(tid) ->
                cond do
                  socket.assigns.turn && socket.assigns.turn["turn_id"] == tid ->
                    {:turn, socket.assigns.turn}

                  socket.assigns.last_turn && socket.assigns.last_turn["turn_id"] == tid ->
                    {:last_turn, socket.assigns.last_turn}

                  true ->
                    nil
                end

              _ ->
                cond do
                  socket.assigns.turn && socket.assigns.turn["turn_id"] ->
                    {:turn, socket.assigns.turn}

                  socket.assigns.last_turn && socket.assigns.last_turn["turn_id"] ->
                    {:last_turn, socket.assigns.last_turn}

                  true ->
                    nil
                end
            end

          attachable? = is_map(entry["usage"]) or is_list(entry["pending_drafts"])

          case {target, attachable?} do
            {{key, turn}, true} ->
              updated = ClayWeb.Chat.Turn.add(turn, entry)
              socket |> stream_insert(:chat, updated) |> assign(key, updated)

            _ ->
              socket |> maybe_close_turn(entry) |> stream_insert(:chat, entry)
          end

        kind when is_member(kind) ->
          turn =
            case {socket.assigns.turn, socket.assigns.last_turn} do
              {nil, %{"turn_id" => _} = turn} when kind == "pad_item" ->
                ClayWeb.Chat.Turn.add(turn, entry)

              {nil, %{"stopped" => true} = turn} when kind == "pad_item" ->
                ClayWeb.Chat.Turn.add(turn, entry)

              {nil, _} ->
                entry
                |> ClayWeb.Chat.Turn.new(socket.assigns.thinking_since)
                |> Map.put("live", socket.assigns.activity)

              {turn, _} ->
                ClayWeb.Chat.Turn.add(turn, entry)
            end

          late? =
            kind == "pad_item" and socket.assigns.agent not in [:running, :stopping] and
              is_nil(socket.assigns.turn)

          turn = if late?, do: ClayWeb.Chat.Turn.close(turn, entry["at"]), else: turn
          closed? = late? or turn["stopped"] == true or turn["complete"] == true

          socket
          |> stream_turn(turn)
          |> assign(
            turn: if(closed?, do: nil, else: turn),
            last_turn: if(closed?, do: turn, else: socket.assigns.last_turn),
            thinking_since: nil
          )
          |> Feeds.area_item_arrived(entry)
          |> pad_arrived(entry, turn)

        # A new question patches the open one's node, so its hook doesn't mount again: tell
        # it the question changed (a desktop session's ask_user has no closing text after it).
        "question" ->
          socket =
            if open,
              do: socket |> stream_insert(:chat, open) |> push_event("chat:question", %{}),
              else: socket

          socket |> assign(open_question: entry) |> Feeds.publish()

        "user" ->
          socket =
            if open,
              do: stream_insert(socket, :chat, ChatComponents.answered(open, entry["text"])),
              else: socket

          entry =
            if open,
              do: ChatComponents.pick(entry, open),
              else: picked_reply(entry, socket.assigns.picked_answer)

          socket = socket |> assign(open_question: nil, picked_answer: nil) |> Feeds.publish()

          socket =
            if entry["queued"] == true do
              assign(
                socket,
                :queued_messages,
                Map.put(socket.assigns.queued_messages, entry["id"], entry)
              )
            else
              socket
              |> close_turn(entry["at"])
              |> assign(
                stopped: false,
                last_turn: nil,
                thinking_since: socket.assigns.thinking_since || entry["at"]
              )
            end

          socket
          |> stream_insert(:chat, entry)
          |> assign(trailing_switch_entry: nil)
          |> push_event("chat:bottom", %{})

        _ ->
          switch? = ChatComponents.agent_switch?(entry)

          socket =
            if switch? and socket.assigns[:trailing_switch_entry] do
              stream_delete(socket, :chat, socket.assigns.trailing_switch_entry)
            else
              socket
            end

          socket =
            socket
            |> maybe_close_turn(entry)
            |> remember_stop(entry)
            |> stream_insert(:chat, entry)
            |> assign(trailing_switch_entry: if(switch?, do: entry, else: nil))
            |> Checks.fit_claim_notice(entry)

          socket =
            cond do
              ChatComponents.resumable?(entry) -> assign(socket, stopped: true)
              entry["kind"] == "assistant" -> assign(socket, stopped: false)
              true -> socket
            end

          socket =
            case ChatComponents.last_reply([entry]) do
              nil -> socket
              line -> assign(socket, last_reply: line)
            end

          # A plugin run's version has its card already; the turn's own card skips it.
          socket =
            case entry do
              %{"kind" => "plugin", "revision" => n} when is_integer(n) ->
                assign(socket, revision_seen: max(socket.assigns.revision_seen, n))

              _ ->
                socket
            end

          socket =
            if socket.assigns.agent in [:running, :stopping],
              do: assign(socket, thinking_since: entry["at"]),
              else: socket

          if open, do: push_event(socket, "chat:question", %{}), else: socket
      end

    socket =
      if entry["kind"] == "assistant",
        do: clear_draft_stream(socket) |> assign(draft: ""),
        else: socket

    {:noreply, socket}
  end

  def info({:chat_draft, text}, socket) do
    {:noreply,
     socket
     |> clear_draft_stream()
     |> assign(draft: text)
     |> push_event("chat:draft_reset", %{})}
  end

  def info({:chat_delta, :reset}, socket) do
    {:noreply,
     socket
     |> clear_draft_stream()
     |> assign(draft: "")
     |> push_event("chat:draft_reset", %{})}
  end

  def info(:flush_chat_draft, socket) do
    case socket.assigns.draft_buffer do
      [] ->
        {:noreply, assign(socket, draft_flush_timer: nil)}

      buffer ->
        chunk = IO.iodata_to_binary(buffer)

        {:noreply,
         socket
         |> assign(draft_buffer: [], draft_flush_timer: nil)
         |> push_event("chat:draft_delta", %{text: chunk})}
    end
  end

  # What the running turn is doing this moment (Agent.Activity), drawn under its line.
  def info({:agent_activity, view}, socket) do
    if thinking_since(view) != thinking_since(socket.assigns.activity),
      do: schedule_thinking(view)

    socket = assign(socket, activity: view)
    socket = if view && view["turn_id"], do: Feeds.turn(socket, view["turn_id"]), else: socket

    case socket.assigns.turn do
      nil ->
        {:noreply, socket}

      turn ->
        prev_calls = get_in(turn, ["live", "calls"])
        next_calls = view && view["calls"]
        turn = Map.put(turn, "live", view)

        socket = assign(socket, turn: turn)

        socket =
          if turn["turn_id"] && !ChatOnly.on?() && !(view && view["long"]) &&
               prev_calls == next_calls,
             do: socket,
             else: push_activity(socket, turn)

        {:noreply, socket}
    end
  end

  def info({:thinking_due, since}, socket) do
    if thinking_since(socket.assigns.activity) == since do
      info({:agent_activity, Map.put(socket.assigns.activity, "long", true)}, socket)
    else
      {:noreply, socket}
    end
  end

  def info({:chat_delta, text}, socket) when is_binary(text) do
    if text == "" do
      {:noreply, socket}
    else
      if socket.assigns.draft == "" and socket.assigns.draft_buffer == [] do
        {:noreply, assign(socket, draft: text)}
      else
        timer =
          socket.assigns.draft_flush_timer ||
            Process.send_after(self(), :flush_chat_draft, 60)

        {:noreply,
         assign(socket,
           draft_buffer: [socket.assigns.draft_buffer, text],
           draft_flush_timer: timer
         )}
      end
    end
  end

  # The agent edits scene.json with its own file tools; pick that up when its turn ends.
  def info({:agent, :idle}, socket) do
    socket =
      socket
      |> Feeds.clear_area_follow()
      |> assign(area_turn: nil, area_follow_target: nil)
      |> assign(
        agent: :idle,
        thinking_since: nil,
        running_choice: nil,
        agent_switch_pending: false
      )
      |> Feeds.publish()
      |> push_event("composer:idle", %{})
      |> park_pad_comments()
      |> then(fn s ->
        case Projects.get(s.assigns.project.id) do
          {:ok, fresh} ->
            s
            |> Shared.put_project(fresh)
            |> assign(
              allowance: Clay.Allowance.snapshot(s.assigns.current_scope),
              allowance_pause: fresh.allowance_pause
            )

          _ ->
            assign(s,
              allowance: Clay.Allowance.snapshot(s.assigns.current_scope),
              allowance_pause: s.assigns.project.allowance_pause
            )
        end
      end)
      |> close_turn(nil)
      |> show_revision()
      |> Editing.load_scene()
      |> Checks.reload_fit_claims()
      |> Comparison.refresh()

    {:noreply,
     if(socket.assigns.open_question, do: push_event(socket, "chat:question", %{}), else: socket)}
  end

  def info({:agent, status}, socket) do
    since =
      if status == :running and socket.assigns.agent not in [:running, :stopping],
        do: System.system_time(:millisecond),
        else: socket.assigns.agent_since

    socket =
      if status == :running and socket.assigns.agent not in [:running, :stopping],
        do: assign(socket, last_turn: nil),
        else: socket

    {:noreply,
     socket
     |> assign(agent: status, agent_since: since)
     |> Feeds.publish()
     |> Comparison.refresh()}
  end

  def info({:codex_probe, _home}, socket) do
    {:noreply, socket |> update(:codex_catalog_revision, &(&1 + 1)) |> refresh_choice()}
  end

  def info({:catalog_updated, _backend}, socket) do
    {:noreply, socket |> update(:codex_catalog_revision, &(&1 + 1)) |> refresh_choice()}
  end

  def info({:agent_running_choice, choice}, socket) do
    pending = if is_nil(choice), do: false, else: socket.assigns.agent_switch_pending
    {:noreply, assign(socket, running_choice: choice, agent_switch_pending: pending)}
  end

  def info({:project, :agent_changed}, socket) do
    case Projects.get(socket.assigns.current_scope, socket.assigns.project.id) do
      {:ok, project} -> {:noreply, socket |> Shared.put_project(project) |> refresh_choice()}
      {:error, _} -> {:noreply, redirect(socket, to: ~p"/")}
    end
  end

  defp send_text(text, params, socket) do
    uploaded? = Enum.any?(socket.assigns.uploads.attach.entries, & &1.done?)
    {socket, images, files} = Media.consume_attachments(socket, text != "")
    images = socket.assigns.compare_images ++ images
    files = socket.assigns.compare_files ++ files
    snapshots = socket.assigns.snapshots

    cond do
      text == "" and images == [] and files == [] and snapshots == [] and
          not Enum.any?(socket.assigns.pad_comments, fn {_, c} ->
            c["pin"] && c["state"] == "next"
          end) ->
        # A mesh or video sent alone went to the pipeline instead.
        socket = if uploaded?, do: HeldRequest.clear(socket), else: HeldRequest.return(socket)

        {:noreply,
         socket
         |> assign(media: Media.photos(socket.assigns.project))
         |> push_event("composer:not_sent", %{})}

      true ->
        text =
          cond do
            text != "" -> text
            snapshots != [] -> "Here's what I'm looking at."
            files != [] -> "Here's a file."
            images != [] -> "Here are some photos."
            true -> "Please use these pinned comments."
          end

        # The agent can't see the viewer, so say where the camera was and what was selected.
        notes = Enum.map(files, &Media.attached_note/1) ++ Enum.map(snapshots, & &1.note)
        text = Enum.join([text | notes], "\n\n")
        all_images = images ++ Enum.map(snapshots, & &1.path)
        area_ctx = Feeds.area_context(socket)

        result =
          case params["then"] do
            "stop" ->
              Agent.interrupt_and_send(socket.assigns.project.id, text, all_images, area_ctx)

            "queue" ->
              Agent.enqueue_message(socket.assigns.project.id, text, all_images, area_ctx)

            _ ->
              Agent.send_message(socket.assigns.project.id, text, all_images, area_ctx)
          end

        case result do
          :ok ->
            socket = assign(socket, thinking_since: socket.assigns.thinking_since || now_iso())
            {:noreply, sent(socket)}

          # It may have gone out, so the browser keeps the text and says to check first.
          {:error, :submission_interrupted} ->
            {:noreply, HeldRequest.clear(socket)}

          {:error, reason} ->
            socket =
              socket
              |> assign(compare_images: images, compare_files: files)
              |> HeldRequest.return()

            if reason == :history_not_saved,
              do: {:noreply, push_event(socket, "composer:not_sent", %{})},
              else: {:noreply, socket}
        end
    end
  end

  defp sent(socket) do
    socket
    |> assign(
      composer: to_form(%{"text" => ""}),
      snapshots: [],
      compare_images: [],
      compare_files: [],
      send_when_attached: nil
    )
    |> HeldRequest.clear()
    |> push_event("composer:sent", %{})
  end

  defp clear_draft_stream(socket) do
    if ref = socket.assigns[:draft_flush_timer], do: Process.cancel_timer(ref)
    assign(socket, draft_buffer: [], draft_flush_timer: nil)
  end

  defp ensure_pin_upload(socket) do
    if Map.has_key?(socket.assigns.uploads, :pin_crop) do
      socket
    else
      socket
      |> allow_upload(
        :pin_crop,
        Clay.Uploads.options(
          accept: ~w(.png),
          max_entries: 1,
          max_file_size: 1_048_576,
          auto_upload: true,
          progress: &pin_crop_progress/3
        )
      )
      |> attach_hook(:pin_upload_config, :after_render, fn socket ->
        push_event(socket, "studio:state", %{pins: %{upload: pin_upload_config(socket)}})
      end)
    end
  end

  defp pin_upload_config(socket) do
    upload = socket.assigns.uploads.pin_crop

    html =
      Phoenix.Component.live_file_input(%{
        __changed__: nil,
        upload: upload,
        rest: %{hidden: true}
      })
      |> Phoenix.HTML.Safe.to_iodata()
      |> IO.iodata_to_binary()

    %{html: html, errors: Enum.map(upload_errors(upload), &inspect/1)}
  end

  defp pin_crop_progress(:pin_crop, entry, socket) do
    if entry.done? do
      result =
        consume_uploaded_entry(socket, entry, fn %{path: file} ->
          result =
            with false <- Clay.Hosted.enabled?(),
                 :ok <-
                   Clay.Authz.authorize(
                     socket.assigns.current_scope,
                     :write,
                     socket.assigns.project
                   ),
                 {:ok, %{size: size}} when size <= 1_048_576 <- File.stat(file),
                 {:ok, bytes} <- File.read(file) do
              Comments.store_crop(socket.assigns.current_scope, socket.assigns.project, bytes)
            else
              _ -> {:error, "Couldn't keep this crop. Try pointing again."}
            end

          {:ok, result}
        end)

      payload =
        case result do
          {:ok, token} -> %{crop: token}
          {:error, reason} -> %{error: reason}
        end

      {:noreply, push_event(socket, "studio:state", %{pins: %{crop: payload}})}
    else
      {:noreply, socket}
    end
  end

  def pad_comment_text(params, socket) do
    case params do
      %{"comment" => %{"text" => text}} when is_binary(text) -> text
      _ -> socket.assigns.pad_comment_form[:text].value || ""
    end
  end

  def pad_comment_error(:unavailable), do: "Comments are only available in Clay Local."

  def pad_comment_error(reason) when is_binary(reason), do: reason

  def pad_comment_error(reason)
      when reason in [:read_only, :insufficient_credits, :allowance_paused],
      do: decline_error(reason)

  def pad_comment_error(_reason), do: "Couldn't send your comment. Try again."

  defp resolved_pad_comments(project) do
    project
    |> Chat.pad_comment_history()
    |> Comments.fold()
    |> Map.new(&{&1["id"], &1})
  end

  defp with_pad_receipts(history, comments) do
    Enum.map(history, fn
      %{"kind" => "pad_comment", "id" => id} = entry -> Map.get(comments, id, entry)
      entry -> entry
    end)
  end

  def with_open_pad_comments(history, comments) do
    visible = MapSet.new(history, & &1["id"])

    older =
      comments
      |> Map.values()
      |> Enum.reject(&MapSet.member?(visible, &1["id"]))
      |> Enum.sort_by(& &1["at"])

    older ++ history
  end

  defp put_pad_comment(socket, comment) do
    comments =
      if comment["state"] in ~w(waiting next),
        do: Map.put(socket.assigns.pad_comments, comment["id"], comment),
        else: Map.delete(socket.assigns.pad_comments, comment["id"])

    status = socket.assigns.pad_comment_status

    status =
      if status && status["id"] == comment["id"],
        do: if(comment["state"] == "carried", do: nil, else: comment),
        else: status

    socket
    |> assign(pad_comments: comments, pad_comment_status: status)
    |> stream_insert(:chat, comment)
    |> then(fn socket ->
      if comment["pin"],
        do: push_event(socket, "studio:state", %{pins: %{receipt: comment}}),
        else: socket
    end)
  end

  defp park_pad_comments(socket) do
    Enum.reduce(socket.assigns.pad_comments, socket, fn
      {_id, %{"state" => "waiting"} = comment}, socket ->
        put_pad_comment(socket, Map.put(comment, "state", "next"))

      _, socket ->
        socket
    end)
  end

  defp detail_questions(_project, nil), do: []

  defp detail_questions(project, item), do: detail_questions(project, item["id"], nil)

  defp detail_questions(project, id, before) do
    page = Chat.conversation_page(project, before)

    if Enum.any?(page.entries, &(&1["id"] == id)) do
      page.entries
      |> Enum.chunk_by(&(&1["kind"] == "user" and &1["queued"] != true))
      |> Enum.find([], fn entries -> Enum.any?(entries, &(&1["id"] == id)) end)
      |> Enum.filter(&(&1["kind"] == "question"))
    else
      if page.older?, do: detail_questions(project, id, page.before), else: []
    end
  end

  defp detail_comments(_project, nil), do: []

  defp detail_comments(project, item) do
    project
    |> resolved_pad_comments()
    |> Map.values()
    |> Enum.filter(&(&1["item"] == item["id"]))
    |> Enum.sort_by(& &1["at"])
  end

  defp pad_areas(items) do
    items
    |> Enum.filter(&is_binary(&1["area_id"]))
    |> Enum.uniq_by(& &1["area_id"])
    |> Enum.take(8)
    |> Enum.map(&%{"id" => &1["area_id"], "name" => &1["area_name"]})
  end

  defp pad_arrived(socket, %{"kind" => "pad_item"} = item, turn) do
    case socket.assigns.pad do
      %{turn: id} = pad ->
        socket =
          if id == turn["id"],
            do: assign(socket, pad: %{pad | last: item["id"], areas: turn["pad"]["areas"] || []}),
            else: socket

        pad = socket.assigns.pad

        if (is_binary(pad.view) and pad.view == item["area_id"]) or
             (not is_binary(pad.view) and id == turn["id"]) do
          socket
          |> assign(pad: %{pad | selected: pad.selected || item})
          |> stream_insert(:pad_items, item, at: 0)
        else
          socket
        end

      _ ->
        socket
    end
  end

  defp pad_arrived(socket, _entry, _turn), do: socket

  # ---- chat --------------------------------------------------------------------

  # Toasts: one line at phone width, no full stop (DESIGN.md).
  def decline_error(:busy), do: "#{ChatOnly.agent_name()} is still on your last message"

  def decline_error(:read_only), do: "Read-only: downloads still work"

  def decline_error(reason) when reason in [:insufficient_credits, :allowance_paused],
    do: "Add an allowance for another change"

  def decline_error(_reason), do: "#{ChatOnly.agent_name()} couldn't start just now"

  defp put_screening_card(socket, card) do
    socket
    |> update(:screening_cards, &Map.put(&1, card["decision"], card))
    |> stream_insert(:chat, card)
  end

  def with_screening_reviews(entries, project) do
    case for(%{"kind" => "screening", "decision" => id} <- entries, do: id) do
      [] ->
        entries

      ids ->
        ChatComponents.screening_reviews(
          entries,
          Clay.Screening.review_states(Project.key(project), ids)
        )
    end
  end

  # A template offer stays open until it's declined or something is said after
  # it: a new chat entry, or the id of the offer that was declined.
  defp settle_offer(socket, %{"kind" => "template"} = offer),
    do: assign(socket, template_offer: offer)

  defp settle_offer(%{assigns: %{template_offer: %{"id" => id}}} = socket, id),
    do: close_offer(socket)

  defp settle_offer(%{assigns: %{template_offer: %{}}} = socket, %{"kind" => kind})
       when kind in ~w(user assistant tool),
       do: close_offer(socket)

  defp settle_offer(socket, _entry), do: socket

  defp close_offer(socket) do
    socket
    |> stream_insert(:chat, ChatComponents.settle(socket.assigns.template_offer))
    |> assign(template_offer: nil)
  end

  # The running turn ends at `at` (nil: now), and its line shows what it did.
  # The header's "Working" clock counts from the message that started the turn,
  # not from when this page opened.
  def running_since(history, true) do
    at =
      case ChatComponents.open_turn(history) do
        %{"since" => since} ->
          since

        _ ->
          history
          |> Enum.reverse()
          |> Enum.find_value(fn entry ->
            if entry["kind"] == "user" and entry["queued"] != true, do: entry["at"]
          end)
      end

    with at when is_binary(at) <- at,
         {:ok, at, _} <- DateTime.from_iso8601(at) do
      DateTime.to_unix(at, :millisecond)
    else
      _ -> System.system_time(:millisecond)
    end
  end

  def running_since(_history, false), do: System.system_time(:millisecond)

  defp maybe_close_turn(%{assigns: %{turn: %{"turn_id" => _}}} = socket, entry) do
    if entry["text"] == "Stopped.", do: close_turn(socket, entry["at"]), else: socket
  end

  defp maybe_close_turn(socket, entry), do: close_turn(socket, entry["at"])

  defp close_turn(%{assigns: %{turn: nil}} = socket, _at), do: socket

  defp close_turn(socket, at) do
    turn = ClayWeb.Chat.Turn.close(socket.assigns.turn, at)

    socket
    |> cancel_turn_stream()
    |> stream_insert(:chat, turn)
    |> assign(turn: nil, last_turn: turn)
  end

  # One trailing update carries the latest accumulated tool/picture state. Phase
  # activity never enters this path. Lifecycle boundaries always settle the card.
  defp stream_turn(socket, turn) do
    now = System.monotonic_time(:millisecond)
    previous = socket.assigns.turn_stream_at

    if is_nil(previous) or now - previous >= 1_000 do
      socket
      |> cancel_turn_stream()
      |> stream_insert(:chat, turn)
      |> assign(turn_stream_at: System.monotonic_time(:millisecond) + 1)
    else
      socket = assign(socket, turn_stream_pending: turn)

      if socket.assigns.turn_stream_timer do
        socket
      else
        token = make_ref()
        timer = Process.send_after(self(), {:turn_stream_flush, token}, 1_000 - (now - previous))
        assign(socket, turn_stream_timer: {timer, token})
      end
    end
  end

  defp flush_turn(%{assigns: %{turn_stream_timer: {_, token}}} = socket, token) do
    turn = socket.assigns.turn_stream_pending

    socket
    |> assign(turn_stream_timer: nil, turn_stream_pending: nil)
    |> stream_insert(:chat, turn)
    |> assign(turn_stream_at: System.monotonic_time(:millisecond) + 1)
  end

  defp flush_turn(socket, _token), do: socket

  defp cancel_turn_stream(socket) do
    if socket.assigns.turn_stream_timer do
      {timer, _} = socket.assigns.turn_stream_timer
      Process.cancel_timer(timer)
    end

    assign(socket, turn_stream_pending: nil, turn_stream_timer: nil)
  end

  defp remember_stop(socket, %{"kind" => "status", "text" => "Stopped."}) do
    case socket.assigns.last_turn do
      nil ->
        socket

      turn ->
        turn = Map.put(turn, "stopped", true)
        socket |> stream_insert(:chat, turn) |> assign(last_turn: turn)
    end
  end

  defp remember_stop(socket, _entry), do: socket

  # The version the agent saved at the end of its turn, as a card with Undo; the card
  # before it keeps Show only.
  def show_revision(socket) do
    case ChatComponents.new_revision(socket.assigns.project, socket.assigns.revision_seen) do
      nil ->
        socket

      card ->
        socket =
          case socket.assigns.revision_card do
            %{} = prev -> stream_insert(socket, :chat, %{prev | "latest" => false})
            nil -> socket
          end

        socket
        |> stream_insert(:chat, card)
        |> assign(revision_seen: card["n"], revision_card: card)
    end
  end

  defp close_question(socket, closed) do
    socket
    |> stream_insert(:chat, closed)
    |> assign(open_question: nil, picked_answer: nil)
    |> Feeds.publish()
  end

  # The reply a tap on an option sent: the answered row already shows it.
  defp picked_reply(entry, nil), do: entry

  defp picked_reply(entry, answer),
    do: if(entry["text"] == answer, do: Map.put(entry, "picked", true), else: entry)

  # Local phases use Delivery's two-per-second channel. The legacy/hosted
  # activity wire remains available when there are no local cue chapters.
  def cue_page(socket, page) do
    with %{"turn_id" => id} = turn <- socket.assigns.turn,
         true <- id == page.turn_id,
         %{result: view} <- Enum.find(Enum.reverse(page.cues), &(&1.kind == :phase)) do
      push_activity(socket, Map.put(turn, "live", Shared.string_keys(view)))
    else
      _ -> socket
    end
  end

  defp push_activity(socket, turn) do
    label = ClayWeb.Chat.Turn.label(turn)

    push_event(socket, "turn:activity", %{
      id: turn["id"],
      label: label,
      detail: phase_detail(turn["live"]),
      calls: get_in(turn, ["live", "calls"]) || [],
      long: label == "Working out the design"
    })
  end

  defp phase_detail(view) do
    case ClayWeb.Chat.Turn.detail(view) do
      {text, since} -> [text, since]
      nil -> nil
    end
  end

  defp thinking_since(%{"phase" => "thinking", "since" => since}), do: since

  defp thinking_since(_), do: nil

  def schedule_thinking(view) do
    if since = thinking_since(view) do
      Process.send_after(
        self(),
        {:thinking_due, since},
        max(since + 90_000 - System.system_time(:millisecond), 0)
      )
    end
  end

  defp now_iso, do: DateTime.utc_now() |> DateTime.to_iso8601()
end
