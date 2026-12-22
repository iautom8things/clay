defmodule ClayWeb.ProjectsLive do
  @moduledoc """
  The projects page (DESIGN.md 7.1): a Continue card for the newest project, a
  grid of studio thumbnails, a search that filters in the browser, and the
  make bar. Sending from the make bar creates a project, titled from the first
  words, and opens it with the message already sent to the agent.

  Files picked with `+`, pasted, or dropped on the page wait in the make bar as
  chips. They stay in the browser (the `.Make` hook), and the server keeps what
  the chips show. Sent with files, the request goes to the new project's
  composer instead, which uploads them and sends the text and files together
  (`ClayWeb.Chat.Composer`).
  """
  use ClayWeb, :live_view

  alias Clay.{Agent, Projects, Thumbnails}
  alias Clay.Projects.Card
  alias ClayWeb.{LocalTime, PageLoads}
  alias ClayWeb.Chat.Composer

  # Cards come from the project rows (Clay.Projects.Card), so a mount reads no
  # project files. Hosted, the mount still counts as one of the account's page
  # loads (ClayWeb.PageLoads).
  @impl Phoenix.LiveView
  def mount(_params, _session, socket), do: PageLoads.mount(socket, ~p"/", fn -> load(socket) end)

  defp load(socket) do
    scope = socket.assigns.current_scope
    records = Projects.cards(scope)

    socket =
      if connected?(socket) do
        Phoenix.PubSub.subscribe(Clay.PubSub, "codex:account")
        Phoenix.PubSub.subscribe(Clay.PubSub, Thumbnails.topic(scope.tenant_id))
        Thumbnails.ensure_cards(records)
        fill(socket, records)
      else
        socket
      end

    # ensure_cards/1 casts ids the server loads, so the pending set read here may
    # not hold them yet; each finished picture is broadcast either way.
    all_cards = Enum.map(records, &Card.view/1)
    default_filter = default_filter(all_cards)

    {:ok,
     assign(socket,
       page_title: "Projects",
       allowance: Clay.Allowance.snapshot(socket.assigns.current_scope),
       calibrated?: Clay.FitCalibration.calibrated?(socket.assigns.current_scope),
       chatgpt: Clay.ChatGPT.status(),
       codex_account:
         if(!Clay.Hosted.enabled?() and !Clay.Local.enabled?(),
           do: Clay.Agent.Codex.AppServer.account_label()
         ),
       cards: all_cards,
       filter: default_filter,
       delete_target: nil,
       pending: if(connected?(socket), do: Thumbnails.pending(), else: MapSet.new()),
       form: to_form(%{"text" => ""}),
       attachments: []
     )}
  end

  # A finished picture has refreshed its card; the rows say what changed. Only
  # with a slot free now: waiting in line would freeze the page and take a place
  # a page load could use. Otherwise the cards stay until the next change.
  @impl Phoenix.LiveView
  def handle_info({:thumb, _slug}, socket) do
    socket =
      case PageLoads.run_now(socket.assigns.current_scope.tenant_id, fn -> cards(socket) end) do
        {:ok, cards} -> assign(socket, cards: cards)
        {:error, :busy} -> socket
      end

    {:noreply, assign(socket, pending: Thumbnails.pending())}
  end

  def handle_info({:codex_probe, _home}, socket) do
    {:noreply, assign(socket, codex_account: Clay.Agent.Codex.AppServer.account_label())}
  end

  @impl Phoenix.LiveView
  def handle_async(:fill, _result, socket), do: {:noreply, assign(socket, cards: cards(socket))}

  # Start from photos opens a new project on Media. Text starts one from a description,
  # with the files the make bar holds.
  @impl Phoenix.LiveView
  def handle_event("create", params, socket) do
    state = Clay.Allowance.snapshot(socket.assigns.current_scope)
    chatgpt = Clay.ChatGPT.status()

    cond do
      state.read_only? or (state.managed? and state.out?) ->
        {:noreply,
         socket
         |> assign(allowance: state)
         |> put_flash(
           :error,
           "Add an allowance to make changes. Your saved projects are still available."
         )}

      # Clay Local: a described project starts a turn, which needs the ChatGPT plan.
      chatgpt.available? and not chatgpt.signed_in? and params["via"] != "photos" ->
        {:noreply,
         socket
         |> assign(chatgpt: chatgpt, form: to_form(%{"text" => params["text"] || ""}))
         |> put_flash(:error, "Sign in with ChatGPT before your first design.")}

      true ->
        create_project(params, socket)
    end
  end

  # The hook says what it holds; the reply says which files the bar took.
  # Hosted keeps Composer.max_entries(); owner-local mode accepts unlimited files.
  def handle_event("make_attach", %{"files" => files}, socket) when is_list(files) do
    hosted? = Clay.Hosted.enabled?()
    max = Composer.max_entries()
    candidates = if hosted?, do: Enum.take(files, max + 1), else: files

    {kept, refused} =
      Enum.reduce(candidates, {socket.assigns.attachments, []}, fn file, {kept, refused} ->
        case attachment(file) do
          {:ok, a} when hosted? and length(kept) >= max ->
            {kept, refused ++ [{a.client_name, :count}]}

          {:ok, a} ->
            {Enum.uniq_by(kept ++ [a], & &1.id), refused}

          {:error, name, reason} ->
            {kept, refused ++ [{name, reason}]}
        end
      end)

    socket = assign(socket, attachments: kept)
    socket = if refused == [], do: socket, else: put_flash(socket, :error, refusal(refused))
    {:reply, %{ids: Enum.map(kept, & &1.id)}, socket}
  end

  def handle_event("make_detach", %{"id" => id}, socket),
    do: {:noreply, update(socket, :attachments, &Enum.reject(&1, fn a -> a.id == id end))}

  def handle_event("set_filter", %{"filter" => filter}, socket)
      when filter in ~w(mine evals all archived) do
    {:noreply, assign(socket, filter: filter)}
  end

  def handle_event("archive_project", %{"id" => id, "archived" => archived}, socket) do
    archived? = archived == "true"

    case Projects.set_archived(socket.assigns.current_scope, id, archived?) do
      {:ok, project} ->
        msg = if archived?, do: "Archived #{project.title}", else: "Restored #{project.title}"
        {:noreply, socket |> assign(cards: cards(socket)) |> put_flash(:info, msg)}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Couldn't update that project.")}
    end
  end

  def handle_event("confirm_delete_project", %{"id" => id}, socket) do
    target = Enum.find(socket.assigns.cards, &(&1.id == id))
    {:noreply, assign(socket, delete_target: target)}
  end

  def handle_event("cancel_delete_project", _params, socket),
    do: {:noreply, assign(socket, delete_target: nil)}

  def handle_event(
        "delete_project",
        _params,
        %{assigns: %{delete_target: %{id: id, title: title}}} = socket
      ) do
    case Projects.delete(socket.assigns.current_scope, id) do
      :ok ->
        updated = cards(socket)

        {:noreply,
         socket
         |> assign(cards: updated, delete_target: nil, pending: Thumbnails.pending())
         |> put_flash(:info, "Deleted #{title}")}

      {:error, _} ->
        {:noreply,
         socket
         |> assign(delete_target: nil)
         |> put_flash(:error, "Couldn't delete #{title}.")}
    end
  end

  def handle_event("delete_project", _params, socket),
    do: {:noreply, assign(socket, delete_target: nil)}

  defp create_project(params, socket) do
    :ok =
      Clay.Authz.authorize(
        socket.assigns.current_scope,
        :create,
        {:tenant, socket.assigns.current_scope.tenant_id}
      )

    text = String.trim(params["text"] || params["title"] || "")
    photos? = params["via"] == "photos"
    files = if photos?, do: [], else: socket.assigns.attachments

    if text == "" and files == [] and not photos? do
      {:noreply, socket}
    else
      case create(socket.assigns.current_scope, Projects.draft_title(text)) do
        {:ok, project} -> {:noreply, open(socket, project, text, files, photos?)}
        {:error, msg} -> {:noreply, put_flash(socket, :error, msg)}
      end
    end
  end

  defp open(socket, project, _text, _files, true = _photos?),
    do: push_navigate(socket, to: ~p"/p/#{project.id}?tab=media")

  defp open(socket, project, text, [], false) do
    with {:error, _} <- Agent.send_message(project.id, text),
         do: Projects.hold_request(project, text, [])

    push_navigate(socket, to: ~p"/p/#{project.id}")
  end

  # The files are in the browser, so the hook hands them to the project's composer, which
  # sends them with the text in one message once they are up. Until then the project holds
  # the text.
  defp open(socket, project, text, files, false) do
    held = Projects.hold_request(project, text, Enum.map(files, & &1.client_name))

    socket
    |> push_event("make:handoff", %{
      project: project.id,
      request: held["id"],
      ids: Enum.map(files, & &1.id)
    })
    |> push_navigate(to: ~p"/p/#{project.id}")
  end

  defp attachment(%{"id" => id, "name" => name, "type" => type, "size" => size} = file)
       when is_binary(id) and is_binary(name) and byte_size(name) in 1..255 do
    with true <- id =~ ~r/\A[a-z0-9]{1,32}\z/,
         :ok <- Composer.check_attachment(name, type, size) do
      {:ok,
       %{
         id: id,
         client_name: name,
         client_type: type,
         preview: preview(file["preview"], name, type)
       }}
    else
      false -> {:error, name, :kind}
      {:error, reason} -> {:error, name, reason}
    end
  end

  defp attachment(_file), do: {:error, nil, :kind}

  # A photo's chip shows the browser's own blob: URL for it, and only that. Chrome can't
  # draw a HEIC, so one shows the photo icon.
  defp preview("blob:" <> _ = url, name, "image/" <> _) when byte_size(url) <= 200,
    do: if(Clay.Pipeline.heic?(name), do: nil, else: url)

  defp preview(_url, _name, _type), do: nil

  defp refusal(refused) do
    if List.keymember?(refused, :count, 1),
      do: "Up to #{Composer.max_entries()} files at a time.",
      else: refused_files(refused)
  end

  defp refused_files([{name, :size}]) when is_binary(name), do: "#{name} is too big to send."
  defp refused_files([{name, :empty}]) when is_binary(name), do: "#{name} is empty."
  defp refused_files([{name, :kind}]) when is_binary(name), do: "#{name} isn't #{kinds()}."
  defp refused_files([_]), do: "That file couldn't be added."
  defp refused_files(refused), do: "#{length(refused)} files couldn't be added."

  defp kinds,
    do: if(Clay.Hosted.enabled?(), do: "a photo or a scan", else: "a photo, a video or a scan")

  @impl Phoenix.LiveView
  def render(assigns) do
    counts = filter_counts(assigns.cards)
    visible = filter_cards(assigns.cards, assigns.filter)
    assigns = assign(assigns, counts: counts, visible_cards: visible)

    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope} class="projects">
      <div id="projects" class="projects-page" phx-hook=".Search">
        <header class="projects-head">
          <div class="projects-mark">
            <span class="projects-logo"><.glyph name="k-clay" class="size-5" /></span> Clay
          </div>
          <h1 class="projects-title">Projects</h1>
          <nav class="projects-nav" aria-label="Primary">
            <.button
              :if={Clay.Proposals.enabled?()}
              id="projects-comparisons"
              navigate={~p"/comparisons"}
              variant="plain"
              size="sm"
            >
              Comparisons
            </.button>
            <.button
              id="projects-usage"
              navigate={~p"/usage"}
              variant="plain"
              size="sm"
            >
              Usage
            </.button>
            <.button
              id="projects-fit"
              navigate={~p"/fit"}
              variant="plain"
              size="sm"
            >
              Fit
            </.button>
          </nav>
          <div :if={@cards != []} class="projects-search">
            <.text_field
              id="project-search"
              name="q"
              variant="search"
              icon="hero-magnifying-glass-mini"
              label="Search projects"
              placeholder={"Search #{length(@cards)} projects"}
              autocomplete="off"
              enterkeyhint="search"
            />
            <.kbd class="projects-search-key">⌘K</.kbd>
          </div>
          <.menu
            id="settings-menu"
            label="Settings"
            icon="hero-ellipsis-horizontal"
            variant="gray"
            class="projects-settings"
          >
            <:header>
              <span id="signed-in-email" class="block break-all">{@current_scope.user.email}</span>
              <span :if={!Clay.Hosted.enabled?()} id="settings-workspace">
                Projects live in
                <span class="font-mono break-words">{wrap_path(Projects.workspace())}</span>
              </span>
              <span :if={@codex_account} id="settings-codex-account">Codex · {@codex_account}</span>
            </:header>
            <:item
              :if={Clay.Agent.Antigravity.Setup.available?()}
              id="settings-antigravity"
              label="Antigravity"
              icon="hero-sparkles"
              navigate={~p"/settings/antigravity"}
            />
            <:item
              id="settings-fit"
              label="Printer fit"
              icon="k-measure"
              navigate={~p"/fit"}
            />
            <:item
              :if={@allowance.managed? or @chatgpt.available?}
              id="settings-allowance"
              label={if(@chatgpt.available?, do: "Model use", else: "Your allowance")}
              icon="hero-chart-bar"
              navigate={~p"/usage"}
            />
            <:item
              id="sign-out"
              label="Sign out"
              icon="hero-arrow-right-start-on-rectangle"
              href={~p"/users/log-out"}
              method="delete"
            />
            <:footer><Layouts.theme_picker id="settings-theme" /></:footer>
          </.menu>
        </header>

        <div :if={@allowance.managed?} class="flex flex-col gap-3 py-3">
          <ClayWeb.AllowanceComponents.gauge state={@allowance} />
          <ClayWeb.AllowanceComponents.read_only :if={@allowance.read_only?} state={@allowance} />
        </div>

        <.notice
          :if={@chatgpt.available? and !@chatgpt.signed_in?}
          id="chatgpt-needed"
          tone="warn"
        >
          Clay Local designs with your ChatGPT plan. Sign in before your first design.
          <.button id="chatgpt-needed-link" navigate={~p"/usage"} variant="plain" size="sm">
            Sign in with ChatGPT
          </.button>
        </.notice>

        <section :if={!@allowance.read_only?} class="projects-hero">
          <h2 class="projects-hero-title">What do you want to make?</h2>
          <p class="projects-hero-sub">
            Describe it, or start from photos of the real thing. Clay turns it into a part you can print.
          </p>
          <.form
            for={@form}
            id="make"
            phx-submit="create"
            phx-hook=".Make"
            class="projects-make"
          >
            <div :if={@attachments != []} id="make-tray" class="projects-make-tray">
              <.chip
                :for={a <- @attachments}
                id={"make-file-#{a.id}"}
                variant="attachment"
                image={a.preview}
                icon={!a.preview && Composer.kind_icon(a)}
                on_remove={
                  JS.dispatch("clay:detach", to: "#make", detail: %{id: a.id})
                  |> JS.push("make_detach", value: %{id: a.id})
                }
                remove_label={"Remove #{a.client_name}"}
                title={a.client_name}
              >
                <span class="max-w-[9rem] truncate">{a.client_name}</span>
              </.chip>
            </div>
            <div class="projects-make-row">
              <%!-- Enter submits through a form's first submit button, so Send is the only one. --%>
              <label
                id="make-attach"
                class="projects-make-attach"
                aria-label={Composer.attach_label()}
                title={Composer.attach_label()}
              >
                <.glyph name="hero-plus" class="size-6" />
                <input
                  id="make-files"
                  type="file"
                  multiple
                  accept={
                    if Clay.Hosted.enabled?(),
                      do: Enum.join(Clay.Uploads.options(accept: Composer.accept())[:accept], ","),
                      else: nil
                  }
                  class="sr-only"
                />
              </label>
              <input
                id="make-text"
                name="text"
                value={@form[:text].value}
                placeholder="What do you want to make?"
                aria-label="What do you want to make?"
                autocomplete="off"
                enterkeyhint="send"
                autofocus={@cards == []}
                class="projects-make-input"
              />
              <.icon_button
                id="make-send"
                type="submit"
                icon="hero-arrow-up-mini"
                label="Start"
                variant="filled"
                size="sm"
                class="projects-make-send"
              />
            </div>
          </.form>
          <div class="projects-ideas">
            <.chip
              id="start-photos"
              variant="suggestion"
              icon="hero-photo"
              phx-click="create"
              phx-value-via="photos"
            >
              Start from photos
            </.chip>
            <.chip
              :for={{label, icon, text} <- ideas()}
              variant="suggestion"
              icon={icon}
              phx-click={JS.dispatch("clay:fill", to: "#make-text", detail: %{value: text})}
            >
              {label}
            </.chip>
          </div>
        </section>

        <.group
          :if={!@calibrated? and !@allowance.read_only?}
          id="fit-onboarding"
          class="projects-fit"
        >
          <.list_row
            id="fit-onboarding-row"
            navigate={~p"/fit"}
            icon="k-measure"
            icon_tone="tint"
            title="Find your printer's fit"
            subtitle="One 30-minute test print, so your parts fit the first time."
            chevron
          />
        </.group>

        <.empty_state
          :if={@cards == []}
          id="projects-empty"
          icon="k-clay"
          title="Make your first part"
          class="projects-empty"
        >
          Say what it is for and roughly how big, or start from photos. Clay models it and shows you.
        </.empty_state>

        <.link
          :for={c <- Enum.take(@visible_cards, 1)}
          id="continue"
          navigate={~p"/p/#{c.id}"}
          class="projects-continue"
          data-project
          data-title={String.downcase(c.title)}
        >
          <.card variant="on_canvas" title={c.title} meta={meta(c, "edited ", @tz_offset)}>
            <:media class="projects-continue-media">
              <.project_thumb card={c} pending={c.id in @pending} aspect="16:10" />
            </:media>
            <:trailing>
              <.badge :if={c.collision} tone="fail" icon="hero-exclamation-triangle-mini">
                Collision
              </.badge>
            </:trailing>
          </.card>
        </.link>

        <div :if={@cards != []} id="projects-sect" class="projects-sect">
          <h2 class="projects-sect-title">Recent</h2>
          <div
            :if={@counts.evals > 0 or @counts.archived > 0}
            id="projects-filters"
            class="projects-filters"
            role="tablist"
            aria-label="Filter projects"
          >
            <.chip
              id="projects-filter-mine"
              variant="filter"
              selected={@filter == "mine"}
              phx-click="set_filter"
              phx-value-filter="mine"
            >
              My Projects ({@counts.mine})
            </.chip>
            <.chip
              :if={@counts.evals > 0}
              id="projects-filter-evals"
              variant="filter"
              selected={@filter == "evals"}
              phx-click="set_filter"
              phx-value-filter="evals"
            >
              Evals &amp; Tests ({@counts.evals})
            </.chip>
            <.chip
              id="projects-filter-all"
              variant="filter"
              selected={@filter == "all"}
              phx-click="set_filter"
              phx-value-filter="all"
            >
              All ({@counts.all})
            </.chip>
            <.chip
              :if={@counts.archived > 0}
              id="projects-filter-archived"
              variant="filter"
              selected={@filter == "archived"}
              phx-click="set_filter"
              phx-value-filter="archived"
            >
              Archived ({@counts.archived})
            </.chip>
          </div>
        </div>
        <div :if={@cards != []} id="project-grid" class="projects-grid">
          <div
            :for={{c, i} <- Enum.with_index(@visible_cards)}
            class={["projects-tile-wrap", i == 0 && "projects-tile-first"]}
            data-project-wrap
            data-title={String.downcase(c.title)}
          >
            <.link
              id={"project-#{c.id}"}
              navigate={~p"/p/#{c.id}"}
              class="projects-tile"
              data-project
              data-title={String.downcase(c.title)}
            >
              <.project_thumb card={c} pending={c.id in @pending} aspect="1:1">
                <:badge :if={c.collision}>
                  <.badge tone="fail" icon="hero-exclamation-triangle-mini">Collision</.badge>
                </:badge>
              </.project_thumb>
              <span class="projects-tile-name">{c.title}</span>
              <span class="projects-tile-meta">{meta(c, "", @tz_offset)}</span>
            </.link>
            <.menu
              :if={!@allowance.read_only?}
              id={"project-actions-#{c.id}"}
              label={"Actions for #{c.title}"}
              icon="hero-ellipsis-horizontal"
              variant="glass"
              size="sm"
              class="projects-tile-menu"
            >
              <:item
                id={"project-archive-#{c.id}"}
                label={if(c.archived, do: "Unarchive", else: "Archive")}
                icon={if(c.archived, do: "hero-archive-box-arrow-down", else: "hero-archive-box")}
                phx-click="archive_project"
                phx-value-id={c.id}
                phx-value-archived={to_string(!c.archived)}
              />
              <:item
                id={"project-delete-#{c.id}"}
                label="Delete"
                icon="hero-trash"
                destructive
                phx-click={
                  JS.push("confirm_delete_project", value: %{id: c.id})
                  |> JS.dispatch("k:popover-open", to: "#project-delete-sheet")
                }
                popovertarget="project-delete-sheet"
              />
            </.menu>
          </div>
        </div>
        <.empty_state
          :if={@cards != [] and @visible_cards == []}
          id="projects-filter-empty"
          icon="hero-folder-open"
          title="No projects in this view"
        >
          Switch to All to see your other projects.
          <:actions>
            <.button phx-click="set_filter" phx-value-filter="all" variant="tinted" size="sm">
              Show all projects
            </.button>
          </:actions>
        </.empty_state>
        <div id="projects-none" class="projects-none">
          <p class="mb-3">No projects match</p>
          <.button id="projects-clear-search" type="button" variant="tinted" size="sm">
            Clear search
          </.button>
        </div>
        <.action_sheet
          id="project-delete-sheet"
          title={
            if @delete_target,
              do: "Delete #{@delete_target.title}?",
              else: "Delete project?"
          }
          message="This permanently deletes the project and its files from disk. This can't be undone."
          confirm_label="Delete"
          on_confirm="delete_project"
        />
        <%!-- Keys out the near-white the card pictures are drawn on (alpha from brightness). --%>
        <svg aria-hidden="true" width="0" height="0" class="absolute">
          <filter id="studio-key" color-interpolation-filters="sRGB">
            <feColorMatrix
              type="matrix"
              values="1 0 0 0 0  0 1 0 0 0  0 0 1 0 0  -30 -30 -30 87.4 0"
              result="key"
            />
            <%!-- Pull the edge in a hair, so no light fringe shows on the dark backdrop. --%>
            <feMorphology in="key" operator="erode" radius="0.6" result="core" />
            <feComposite in="key" in2="core" operator="in" />
          </filter>
        </svg>
      </div>
    </Layouts.app>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".Make">
      // The make bar's files stay in the browser until a project opens. + picks them; an image
      // pasted outside the search field, or a file dropped anywhere on the page, adds them too.
      // The server keeps what the chips show and replies with the files it took. Sending with
      // files hands them to the new project's composer (window.clayHandoff), which uploads them
      // and sends them with the text the project holds. Every clipboard image is image.png, so
      // each gets its own name.
      export default {
        mounted() {
          this.files = new Map()
          const picker = this.el.querySelector("#make-files")
          picker.addEventListener("change", () => {
            this.add([...picker.files])
            picker.value = ""
          })
          this.el.addEventListener("clay:detach", e => this.forget(e.detail.id))
          // A patch mid-drag keeps the bar lit.
          this.js().ignoreAttributes(this.el, ["data-dropping"])
          this.onPaste = e => {
            if (document.activeElement?.id === "project-search") return
            // A HEIC copied in Finder can come with no type, so its name says it's a photo.
            const images = [...(e.clipboardData?.items || [])]
              .filter(item => item.kind === "file")
              .map(item => item.getAsFile())
              .filter(file => file && (file.type.startsWith("image/") || /\.(heic|heif)$/i.test(file.name)))
            if (images.length === 0) return
            if (!e.clipboardData.types.includes("text/plain")) e.preventDefault()
            const stamp = Date.now()
            this.add(images.map((file, i) => {
              if (file.name && file.name !== "image.png") return file
              const ext = (file.type.split("/")[1] || "png").replace("jpeg", "jpg")
              return new File([file], `pasted_${stamp}_${i + 1}.${ext}`, {type: file.type})
            }))
          }
          // The bar lights up while files are dragged over the page. dragover repeats, so when
          // it stops the drag has left.
          const dragging = e => [...(e.dataTransfer?.types || [])].includes("Files")
          this.onDragOver = e => {
            if (!dragging(e)) return
            e.preventDefault()
            this.el.toggleAttribute("data-dropping", true)
            clearTimeout(this.dragEnd)
            this.dragEnd = setTimeout(() => this.el.removeAttribute("data-dropping"), 150)
          }
          this.onDrop = e => {
            if (!dragging(e)) return
            e.preventDefault()
            this.el.removeAttribute("data-dropping")
            this.add([...e.dataTransfer.files])
          }
          window.addEventListener("paste", this.onPaste)
          window.addEventListener("dragover", this.onDragOver)
          window.addEventListener("drop", this.onDrop)
          this.handleEvent("make:handoff", ({project, request, ids}) => {
            const files = ids.map(id => this.files.get(id)?.file).filter(Boolean)
            window.clayHandoff = {project, request, files}
          })
        },
        // A reconnect starts the page over on the server, so the chips come back from here.
        reconnected() {
          if (this.files.size > 0) this.push([...this.files.values()].map(f => f.meta))
        },
        destroyed() {
          window.removeEventListener("paste", this.onPaste)
          window.removeEventListener("dragover", this.onDragOver)
          window.removeEventListener("drop", this.onDrop)
          clearTimeout(this.dragEnd)
          for (const id of [...this.files.keys()]) this.forget(id)
        },
        add(files) {
          const metas = files.map(file => {
            const id = Math.random().toString(36).slice(2, 12)
            const preview = file.type.startsWith("image/") ? URL.createObjectURL(file) : null
            const meta = {id, name: file.name, type: file.type, size: file.size, preview}
            this.files.set(id, {file, meta})
            return meta
          })
          if (metas.length > 0) this.push(metas)
        },
        push(metas) {
          this.pushEvent("make_attach", {files: metas}, ({ids}) => {
            const kept = new Set(ids)
            for (const {id} of metas) if (!kept.has(id)) this.forget(id)
          })
        },
        forget(id) {
          const preview = this.files.get(id)?.meta.preview
          if (preview) URL.revokeObjectURL(preview)
          this.files.delete(id)
        },
      }
    </script>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".Search">
      // Search filters in the browser, with no server event: a style rule hides the cards
      // whose title doesn't contain the query, so a patch (a new thumbnail) can't undo it.
      // ⌘K or / focuses the field.
      export default {
        mounted() {
          this.style = document.createElement("style")
          document.head.appendChild(this.style)
          this.onInput = e => { if (e.target.id === "project-search") this.filter(e.target.value) }
          this.onClick = e => {
            if (e.target.closest("#projects-clear-search")) {
              const field = document.getElementById("project-search")
              if (field) {
                field.value = ""
                field.focus()
              }
              this.filter("")
            }
          }
          this.el.addEventListener("input", this.onInput)
          this.el.addEventListener("click", this.onClick)
          this.onKey = e => {
            const field = document.getElementById("project-search")
            if (!field) return
            const typing = /^(INPUT|TEXTAREA|SELECT)$/.test(document.activeElement?.tagName)
            if ((e.key === "k" && (e.metaKey || e.ctrlKey)) || (e.key === "/" && !typing)) {
              e.preventDefault()
              field.focus()
              field.select()
            }
          }
          document.addEventListener("keydown", this.onKey)
        },
        updated() { this.filter(document.getElementById("project-search")?.value || "") },
        destroyed() {
          this.style.remove()
          this.el.removeEventListener("click", this.onClick)
          document.removeEventListener("keydown", this.onKey)
        },
        // Every word has to appear in the title, in any order: "lid slant" finds
        // "Slant 3D: lid latch".
        filter(raw) {
          const words = raw.toLowerCase().split(/\s+/).filter(Boolean)
          if (words.length === 0) {
            this.el.removeAttribute("data-searching")
            this.style.textContent = ""
            return
          }
          this.el.setAttribute("data-searching", "")
          const match = words.map(w => `[data-title*=${JSON.stringify(w)}]`).join("")
          const hits = this.el.querySelectorAll(`[data-project-wrap]${match}`).length
          this.style.textContent =
            `#projects [data-project-wrap]:not(${match}) { display: none !important; }` +
            `#projects #continue { display: none !important; }` +
            `#projects .projects-tile-first { display: block; }` +
            (hits ? "" : "#projects-none { display: block; }")
        },
      }
    </script>
    """
  end

  attr :card, :map, required: true
  attr :pending, :boolean, default: false
  attr :aspect, :string, default: "1:1"
  slot :badge

  defp project_thumb(assigns) do
    ~H"""
    <.thumbnail
      src={@card.thumb}
      alt=""
      aspect={@aspect}
      class="projects-thumb"
      data-photo={@card.photo}
    >
      <:badge :for={badge <- @badge}>{render_slot(badge)}</:badge>
      <.ring :if={@pending} size="lg" label="Drawing the picture" />
      <.glyph :if={!@pending} name="k-clay" class="size-10" />
    </.thumbnail>
    """
  end

  defp ideas do
    [
      {"A Gridfinity bin", "hero-squares-2x2", "A Gridfinity bin for 10 mm drill bits"},
      {"A wall hook", "hero-paper-clip",
       "A hook for a 19 mm board that holds a 40 mm tape measure"}
    ]
  end

  # Rows with no current card (new folders, or the first load after cards
  # arrived) are read off the mount; the page shows them when they land.
  defp fill(socket, records) do
    case for(record <- records, is_nil(Card.current(record.card)), do: record.id) do
      [] ->
        socket

      ids ->
        scope = socket.assigns.current_scope
        start_async(socket, :fill, fn -> Projects.fill_cards(scope, ids) end)
    end
  end

  defp cards(socket),
    do: socket.assigns.current_scope |> Projects.cards() |> Enum.map(&Card.view/1)

  defp eval_or_test?(card) do
    title = card.title || ""
    slug = card.slug || ""

    Regex.match?(~r/\A(Eval:|Thing \d+\b|Smoke\b|Benchmark\b|Throwaway\b)/i, title) or
      String.starts_with?(slug, "eval_")
  end

  defp default_filter(cards) do
    if Enum.any?(cards, &(!&1.archived and !eval_or_test?(&1))), do: "mine", else: "all"
  end

  defp filter_counts(cards) do
    archived = Enum.count(cards, & &1.archived)
    active = Enum.reject(cards, & &1.archived)
    evals = Enum.count(active, &eval_or_test?/1)
    %{mine: length(active) - evals, evals: evals, all: length(active), archived: archived}
  end

  defp filter_cards(cards, "archived"), do: Enum.filter(cards, & &1.archived)
  defp filter_cards(cards, "all"), do: Enum.reject(cards, & &1.archived)
  defp filter_cards(cards, "evals"), do: Enum.filter(cards, &(!&1.archived and eval_or_test?(&1)))
  defp filter_cards(cards, _mine), do: Enum.filter(cards, &(!&1.archived and !eval_or_test?(&1)))

  defp meta(card, verb, offset) do
    [count(card), verb <> ago(card.touched, System.os_time(:second), offset)]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join(" · ")
  end

  defp count(%{parts: 1}), do: "1 part"
  defp count(%{parts: n}) when n > 1, do: "#{n} parts"
  defp count(%{objects: 0}), do: "No model yet"
  defp count(%{objects: 1}), do: "1 object"
  defp count(%{objects: n}), do: "#{n} objects"

  # A path that wraps after a separator rather than mid-name: "/home/<wbr>maker/<wbr>Clay".
  defp wrap_path(path) do
    path
    |> String.split(~r{(?<=/)}, trim: true)
    |> Enum.map(&(&1 |> html_escape() |> safe_to_string()))
    |> Enum.intersperse("<wbr>")
    |> raw()
  end

  @doc false
  # Posix seconds as "just now", "12 min ago", "3 h ago", "Yesterday", a weekday within the
  # week, else "Sep 28", with days on the viewer's clock (ClayWeb.LocalTime).
  def ago(at, now, offset \\ nil)
  def ago(0, _now, _offset), do: ""

  def ago(at, now, offset) do
    s = now - at
    local = at |> DateTime.from_unix!() |> LocalTime.to_local(offset)
    today = now |> DateTime.from_unix!() |> LocalTime.to_local(offset) |> NaiveDateTime.to_date()
    days = Date.diff(today, NaiveDateTime.to_date(local))

    cond do
      s < 60 -> "just now"
      s < 3600 -> "#{div(s, 60)} min ago"
      days == 0 -> "#{div(s, 3600)} h ago"
      days == 1 -> "Yesterday"
      days < 7 -> Calendar.strftime(local, "%A")
      true -> Calendar.strftime(local, "%b %-d")
    end
  end

  # A second "New project" is "New project 2".
  defp create(scope, title, n \\ 1) do
    name = if n == 1, do: title, else: "#{title} #{n}"

    case Projects.create(scope, name, auto_title: true) do
      {:error, msg} = error ->
        if n < 20 and String.ends_with?(msg, "already exists"),
          do: create(scope, title, n + 1),
          else: error

      ok ->
        ok
    end
  end
end
