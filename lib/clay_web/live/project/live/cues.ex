defmodule ClayWeb.Project.Live.Cues do
  @moduledoc """
  Studio transport only. The browser acknowledges each bounded page after applying
  it, then D3's director can request another. Socket state holds a subscription
  reference and one cursor, never the cue journal.
  """
  import Phoenix.Component
  import Phoenix.LiveView
  alias Clay.Studio.Cues, as: Delivery
  alias Clay.Workpad.Drafts

  def init(socket) do
    socket =
      assign(socket,
        studio_subscription: nil,
        studio_cursor: nil,
        studio_acknowledged: nil,
        contender_subscriptions: %{}
      )

    if connected?(socket) do
      case Delivery.subscribe(socket.assigns.current_scope, socket.assigns.project.id) do
        {:ok, ref} -> assign(socket, studio_subscription: ref)
        _ -> socket
      end
    else
      socket
    end
  end

  def sync_contenders(socket, round) do
    existing = Map.get(socket.assigns, :contender_subscriptions, %{})

    ids =
      if round && Clay.Proposals.Round.open?(round),
        do: for(p <- round.proposals, p.project_id, do: p.project_id),
        else: []

    wanted = if connected?(socket) && is_nil(socket.assigns.project.parent_id), do: ids, else: []

    wanted =
      Enum.filter(wanted, fn id ->
        case Clay.Projects.get(socket.assigns.current_scope, id) do
          {:ok, fork} -> fork.parent_id == socket.assigns.project.id
          _ -> false
        end
      end)

    for {id, sub} <- existing, id not in wanted, do: Delivery.unsubscribe(sub.ref)
    subs = Map.take(existing, wanted)

    subs =
      Enum.reduce(wanted, subs, fn id, subs ->
        if Map.has_key?(subs, id) do
          subs
        else
          case Delivery.subscribe(socket.assigns.current_scope, id,
                 parent_id: socket.assigns.project.id
               ) do
            {:ok, ref} -> Map.put(subs, id, %{ref: ref, cursor: nil})
            _ -> subs
          end
        end
      end)

    assign(socket, contender_subscriptions: subs)
  end

  def handle_project_event("studio_ack", %{"turn_id" => turn, "through_seq" => seq}, socket) do
    cursor = {turn, seq}

    socket =
      if socket.assigns.studio_cursor == cursor && socket.assigns.studio_acknowledged != cursor do
        Delivery.ack_async(socket.assigns.studio_subscription, turn, seq)
        assign(socket, studio_acknowledged: cursor)
      else
        socket
      end

    subs =
      Map.new(socket.assigns.contender_subscriptions, fn {id, sub} ->
        if sub.cursor == cursor && Map.get(sub, :acknowledged) != cursor do
          Delivery.ack_async(sub.ref, turn, seq)
          {id, Map.put(sub, :acknowledged, cursor)}
        else
          {id, sub}
        end
      end)

    {:noreply, assign(socket, contender_subscriptions: subs)}
  end

  def handle_project_event("studio_resume", params, socket) do
    cursor = {params["turn_id"], params["through_seq"]}

    case Delivery.resume(socket.assigns.studio_subscription, cursor) do
      {:ok, accepted} ->
        {:noreply, assign(socket, studio_cursor: accepted, studio_acknowledged: nil)}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_project_event(_event, _params, socket), do: {:noreply, socket}

  def info({:studio_cues, ref, page}, %{assigns: %{studio_subscription: ref}} = socket) do
    cond do
      Clay.Authz.authorize(socket.assigns.current_scope, :read, socket.assigns.project) != :ok ->
        Delivery.unsubscribe(ref)
        {:noreply, redirect(socket, to: "/")}

      page.project_id != socket.assigns.project.id ->
        {:noreply, socket}

      duplicate?(socket.assigns.studio_cursor, page) ->
        {:noreply, socket}

      gap?(socket.assigns.studio_cursor, page) ->
        Delivery.resume(ref, nil)
        {:noreply, assign(socket, studio_cursor: nil)}

      true ->
        {:noreply,
         socket
         |> ClayWeb.Project.Live.Feeds.cue_page(page)
         |> ClayWeb.Project.Live.Conversation.cue_page(page)
         |> assign(studio_cursor: {page.turn_id, page.through_seq}, studio_acknowledged: nil)
         |> push_event("studio:cues", page)}
    end
  end

  def info({:studio_cues_closed, ref}, %{assigns: %{studio_subscription: ref}} = socket),
    do: {:noreply, redirect(socket, to: "/")}

  def info({:studio_cues, ref, %{project_id: _} = page}, socket) do
    subs = socket.assigns.contender_subscriptions

    case subs[page.project_id] do
      %{ref: ^ref} = sub ->
        with :ok <-
               Clay.Authz.authorize(socket.assigns.current_scope, :read, socket.assigns.project),
             {:ok, fork} <- Clay.Projects.get(socket.assigns.current_scope, page.project_id),
             true <-
               fork.parent_id == socket.assigns.project.id and Clay.Proposals.feed_open?(fork) do
          cond do
            duplicate?(sub.cursor, page) ->
              {:noreply, socket}

            gap?(sub.cursor, page) ->
              Delivery.resume(ref, nil)

              {:noreply,
               assign(socket, contender_subscriptions: put_in(subs[page.project_id].cursor, nil))}

            true ->
              page = open_drafts_only(page, fork)

              page =
                page
                |> Map.put(:contender_id, page.project_id)
                |> Map.put(:manifests, ClayWeb.Project.Compare.cue_manifests(fork, page.cues))

              {:noreply,
               socket
               |> assign(
                 contender_subscriptions:
                   Map.put(
                     subs,
                     page.project_id,
                     Map.merge(sub, %{cursor: {page.turn_id, page.through_seq}, acknowledged: nil})
                   )
               )
               |> push_event("studio:cues", page)}
          end
        else
          _ ->
            Delivery.unsubscribe(ref)
            {:noreply, assign(socket, contender_subscriptions: Map.delete(subs, page.project_id))}
        end

      _ ->
        {:noreply, socket}
    end
  end

  def info({:studio_cues_closed, ref}, socket) do
    subs = Map.reject(socket.assigns.contender_subscriptions, fn {_id, sub} -> sub.ref == ref end)

    if subs == socket.assigns.contender_subscriptions,
      do: {:noreply, socket},
      else: {:noreply, assign(socket, contender_subscriptions: subs)}
  end

  def info(_message, socket), do: {:noreply, socket}

  # Delivery drops a removed draft's cues when it sends a page, but a page can
  # wait in this mailbox while the contender discards that draft. Checking again
  # here keeps its cues off the stage. A discard reserves the id before it
  # removes the folder, so this holds while the files are still going.
  @cue_lists [:cues, :chapter_cues]

  defp open_drafts_only(page, fork) do
    ids =
      for key <- @cue_lists,
          %{feed_id: "draft:" <> id} <- Map.fetch!(page, key),
          uniq: true,
          do: id

    gone = for id <- ids, not Drafts.open?(fork, id), do: "draft:" <> id

    Enum.reduce(@cue_lists, page, fn key, page ->
      Map.update!(page, key, &Enum.reject(&1, fn cue -> cue.feed_id in gone end))
    end)
  end

  defp duplicate?({turn, seq}, %{turn_id: turn, through_seq: through}), do: through <= seq
  defp duplicate?(_, _), do: false
  defp gap?(_, %{snapshot: true, from_seq: 1}), do: false
  defp gap?({turn, seq}, %{turn_id: turn, from_seq: from}), do: from != seq + 1
  defp gap?({turn, _}, %{turn_id: next, from_seq: 1}) when turn != next, do: false
  defp gap?(_, _), do: true
end
