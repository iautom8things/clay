defmodule ClayWeb.OpenPages do
  @max 4

  @moduledoc """
  Hosted, how many signed-in pages an account keeps open on control.

  A page in the `:authenticated` live session keeps what its mount read for
  as long as it stays connected: up to about 64 MB for a project page at the
  mirror's caps. Control is one
  small node shared by every tenant, so an account keeps at most #{@max}
  connected. The on_mount hook refuses one more before the page's own mount
  reads anything and sends it to `/open-pages`, a static page with no socket,
  whose "Open here" closes the account's oldest page to make room. A closed
  page goes to the same static page. Local Clay counts nothing.

  Only connected pages count. A dead render holds nothing once it is sent,
  and while a reloaded page renders, its old copy is still connected.
  `ClayWeb.PageLoads` bounds how many project pages and projects pages an
  account loads at once, dead or connected. A page that joins over the
  socket of one already counted replaces it and closes it: that tab
  navigated, and the page it left is already on its way out. A script
  joining many pages over one socket keeps only the last. At the cap, a page
  that joins with the id of one already counted replaces it too: that tab's
  socket dropped without a close frame and it rejoined on a new one, while
  its old page still counts until the old socket times out. Below the cap,
  both stay: a duplicated or restored tab reuses the cached page, and with
  it the original's id. So several pages can share an id, and at the cap a
  join with it replaces only the oldest.

  One user has one tenant (`users.tenant_id` is unique), so the count is the
  tenant's.
  """
  use GenServer
  use ClayWeb, :verified_routes

  import Phoenix.LiveView, only: [attach_hook: 4, connected?: 1, redirect: 2]

  @doc "The most pages an account keeps open."
  @spec max() :: pos_integer()
  def max, do: @max

  def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @doc """
  Counts the calling page, the LiveView `id` connected over `transport`,
  against the tenant, or `{:error, :full}` at the cap.
  """
  @spec join(Ecto.UUID.t(), pid(), String.t()) :: :ok | {:error, :full}
  def join(tenant_id, transport, id),
    do: GenServer.call(__MODULE__, {:join, tenant_id, self(), transport, id})

  @doc "How many pages the tenant has open."
  @spec count(Ecto.UUID.t()) :: non_neg_integer()
  def count(tenant_id), do: GenServer.call(__MODULE__, {:count, tenant_id})

  @doc """
  At the cap, closes the tenant's oldest page: it stops counting at once and
  gets `{ClayWeb.OpenPages, :close}`, which the on_mount hook turns into a
  redirect.
  """
  @spec make_room(Ecto.UUID.t()) :: :ok
  def make_room(tenant_id), do: GenServer.call(__MODULE__, {:make_room, tenant_id})

  @doc "`path` when it is a page this counts, else the projects page."
  @spec return_path(term()) :: String.t()
  def return_path(path) when path in ["/", "/usage", "/fit", "/comparisons"], do: path

  def return_path("/p/" <> slug = path) do
    if slug =~ ~r/\A[A-Za-z0-9_-]+\z/, do: path, else: ~p"/"
  end

  def return_path(_path), do: ~p"/"

  def on_mount(:default, params, _session, socket) do
    if Clay.Hosted.enabled?() and connected?(socket),
      do: admit(socket, page(socket.view, params)),
      else: {:cont, socket}
  end

  defp admit(socket, page) do
    case join(socket.assigns.current_scope.tenant_id, socket.transport_pid, socket.id) do
      :ok -> {:cont, attach_hook(socket, __MODULE__, :handle_info, &closed(&1, &2, page))}
      {:error, :full} -> refuse(socket, page, false)
    end
  end

  defp closed({__MODULE__, :close}, socket, page), do: refuse(socket, page, true)
  defp closed(_message, socket, _page), do: {:cont, socket}

  defp refuse(socket, page, closed?) do
    query = if closed?, do: [return_to: page, closed: true], else: [return_to: page]
    {:halt, redirect(socket, to: ~p"/open-pages?#{query}")}
  end

  # The pages of the `:authenticated` live session, from the route's params.
  defp page(ClayWeb.ProjectLive, %{"slug" => slug}), do: ~p"/p/#{slug}"
  defp page(ClayWeb.UsageLive, _params), do: ~p"/usage"
  defp page(ClayWeb.FitLive, _params), do: ~p"/fit"
  defp page(ClayWeb.ComparisonsLive, _params), do: ~p"/comparisons"
  defp page(_view, _params), do: ~p"/"

  ## Server

  @impl GenServer
  def init(:ok), do: {:ok, %{tenants: %{}, refs: %{}}}

  @impl GenServer
  def handle_call({:join, tenant_id, pid, transport, id}, _from, state) do
    state =
      state
      |> forget_exited(tenant_id)
      |> replace(tenant_id, fn {_ref, _pid, left_transport, _id} ->
        left_transport == transport
      end)
      |> replace_rejoined(tenant_id, id)

    pages = Map.get(state.tenants, tenant_id, [])

    if length(pages) >= @max do
      {:reply, {:error, :full}, state}
    else
      ref = Process.monitor(pid)

      {:reply, :ok,
       %{
         tenants: Map.put(state.tenants, tenant_id, pages ++ [{ref, pid, transport, id}]),
         refs: Map.put(state.refs, ref, tenant_id)
       }}
    end
  end

  def handle_call({:count, tenant_id}, _from, state) do
    state = forget_exited(state, tenant_id)
    {:reply, length(Map.get(state.tenants, tenant_id, [])), state}
  end

  def handle_call({:make_room, tenant_id}, _from, state) do
    state = forget_exited(state, tenant_id)

    case Map.get(state.tenants, tenant_id, []) do
      [oldest | _] = pages when length(pages) >= @max ->
        {:reply, :ok, close(state, oldest)}

      _pages ->
        {:reply, :ok, state}
    end
  end

  @impl GenServer
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state),
    do: {:noreply, forget(state, ref)}

  # Closes the tenant's pages that the joining page replaces.
  defp replace(state, tenant_id, replaced?) do
    for page <- Map.get(state.tenants, tenant_id, []),
        replaced?.(page),
        reduce: state,
        do: (state -> close(state, page))
  end

  # At the cap, a page with the joining page's id is that tab's, left on its
  # dropped socket. Below the cap, it is a duplicated or restored tab, whose
  # original stays open. Duplicates share the id, so only the oldest closes.
  defp replace_rejoined(state, tenant_id, id) do
    pages = Map.get(state.tenants, tenant_id, [])
    rejoined = length(pages) >= @max && List.keyfind(pages, id, 3)
    if rejoined, do: close(state, rejoined), else: state
  end

  defp close(state, {ref, pid, _transport, _id}) do
    send(pid, {__MODULE__, :close})
    forget(state, ref)
  end

  # A page that exited can still be listed while its :DOWN waits behind this call.
  defp forget_exited(state, tenant_id) do
    for {ref, pid, _transport, _id} <- Map.get(state.tenants, tenant_id, []),
        not Process.alive?(pid),
        reduce: state,
        do: (state -> forget(state, ref))
  end

  defp forget(state, ref) do
    Process.demonitor(ref, [:flush])

    case Map.pop(state.refs, ref) do
      {nil, _refs} ->
        state

      {tenant_id, refs} ->
        pages = state.tenants |> Map.fetch!(tenant_id) |> List.keydelete(ref, 0)

        tenants =
          if pages == [],
            do: Map.delete(state.tenants, tenant_id),
            else: Map.put(state.tenants, tenant_id, pages)

        %{tenants: tenants, refs: refs}
    end
  end
end
