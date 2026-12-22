defmodule ClayWeb.Chat.Composer do
  @moduledoc """
  The composer (DESIGN.md 5.7): a capsule field that grows to five lines,
  `+` to attach photos, a video or a scan, and the send button inside the
  field. While the agent works the button is Stop; typing then shows Send
  beside it, which queues. Attachments and views of the model wait above the
  field as chips. Suggestions sit above it and hide while you type.

  `#composer` keeps its hook: it grows with the text, sends on Enter with a
  hardware keyboard, clears once the server says the message went out
  (`composer:sent`), and turns a pasted image, or files dropped anywhere on
  the page, the stage included, into attachments. It also
  takes the handoff from the projects page's make bar: the files sent from
  there, which it sends with the text the project holds once they are up.
  `held` is that message until then, and a notice says what holds it up.
  """
  use ClayWeb, :html

  alias ClayWeb.{ChatComponents, ChatOnly}

  # Explicit MIME wildcards make iOS offer "Take Photo or Video" and the whole library.
  # The image extensions catch photos the browser gives no type, like HEIC from Finder.
  @accept ~w(image/* video/* .jpg .jpeg .png .webp .heic .heif .usdz .usd .obj .ply .stl .glb .gltf .3mf .off .step .stp .scad)
  @max_file_size 2_000_000_000
  @max_entries 8
  # Two rows of photo thumbnails hold 8. Past that, 7 show with a "+N more" chip
  # (`.kc-attachments[data-capped]` in chat.css hides the rest).
  @attachments_fit 8
  @attachments_shown 7

  @doc "What `+` takes, before hosted narrows it (`Clay.Uploads.options/1`)."
  def accept, do: @accept

  @doc "Accepted file types for LiveView upload config: unrestricted locally, strict hosted."
  def upload_accept, do: if(Clay.Hosted.enabled?(), do: @accept, else: :any)

  def max_file_size, do: Clay.Uploads.max_file_size(@max_file_size)

  @doc "How many files `+` takes at once, here and in the make bar."
  def max_entries, do: Clay.Uploads.max_entries(@max_entries)

  @doc """
  Whether `+` takes a file, by its name, MIME type and size in bytes: `:ok`,
  or `{:error, reason}` with `:kind`, `:empty` or `:size` (too big). The make
  bar checks with it before a file travels to a new project's composer.
  Hosted takes images, meshes and STEP files, each kind up to its own limit.
  Local mode accepts any non-empty file with no size or type restriction.
  """
  def check_attachment(name, type, size)
      when is_binary(name) and is_binary(type) and is_integer(size) do
    if Clay.Hosted.enabled?() do
      opts = Clay.Uploads.options(accept: @accept, max_file_size: @max_file_size)
      ext = String.downcase(Path.extname(name))

      kind? =
        Enum.any?(opts[:accept], fn
          "." <> _ = accepted -> accepted == ext
          accepted -> String.starts_with?(type, String.trim_trailing(accepted, "*"))
        end)

      cond do
        not kind? -> {:error, :kind}
        size < 1 -> {:error, :empty}
        size > byte_limit(name) -> {:error, :size}
        true -> :ok
      end
    else
      if size < 1, do: {:error, :empty}, else: :ok
    end
  end

  def check_attachment(_name, _type, _size), do: {:error, :kind}

  # Hosted accepts only the kinds Clay.Uploads has a limit for.
  defp byte_limit(name) do
    {:ok, bytes} = Clay.Uploads.byte_limit(name)
    bytes
  end

  @doc "The `+` button's label: what it takes."
  def attach_label do
    if Clay.Hosted.enabled?(),
      do: "Add photos or a scan",
      else: "Add photos, videos, scans or files"
  end

  attr :id, :string, default: "composer", doc: "the field's id; the form is <id>-form"
  attr :form, :any, required: true, doc: "the composer form (text)"
  attr :upload, :any, default: nil, doc: "the attach upload config; nil in the /design catalog"
  attr :snapshots, :list, default: []
  attr :project, :any, required: true
  attr :running, :boolean, default: false
  attr :stopping, :boolean, default: false

  attr :steers, :boolean,
    default: false,
    doc: "a running turn takes the message at its next step (`Clay.Agent.steers?/1`)"

  attr :speculate, :boolean, default: false
  attr :placeholder, :string, required: true

  attr :compare_images, :list, default: []
  attr :compare_files, :list, default: []

  attr :held, :map,
    default: nil,
    doc: "a first message not sent yet (`ClayWeb.Project.Live.HeldRequest`)"

  def composer(assigns) do
    count =
      length(entries(assigns.upload)) + length(assigns.snapshots) +
        length(assigns.compare_images) + length(assigns.compare_files)

    assigns =
      assign(assigns,
        attach_label: attach_label(),
        upload_errors: if(assigns.upload, do: upload_errors(assigns.upload), else: []),
        attachments: count,
        hidden: if(count > @attachments_fit, do: count - @attachments_shown, else: 0)
      )

    ~H"""
    <.form
      for={@form}
      id={"#{@id}-form"}
      phx-submit="send"
      phx-change="validate_media"
      phx-drop-target={@upload && @upload.ref}
      class="kc-composer"
      data-running={to_string(@running)}
      data-agent-stopping={@stopping}
    >
      <div
        :if={@attachments > 0}
        id={"#{@id}-attachments"}
        class="kc-attachments"
        data-capped={@hidden > 0}
      >
        <.chip
          :for={snap <- @snapshots}
          id={"snap-#{Path.basename(snap.path, ".png")}"}
          variant="attachment"
          image={ChatComponents.image_url(@project, snap.path)}
          on_remove={JS.push("remove_snapshot", value: %{path: snap.path})}
          remove_label="Remove this view"
          phx-mounted={JS.focus(to: "#composer")}
        >
          This view
        </.chip>
        <.chip
          :for={path <- @compare_images}
          variant="attachment"
          thumb
          image={ChatComponents.image_url(@project, path)}
          on_remove={JS.push("compare_image_remove", value: %{path: path})}
          remove_label="Remove photo"
        >
          Photo
        </.chip>
        <.chip
          :for={path <- @compare_files}
          variant="attachment"
          icon="hero-document-mini"
          on_remove={JS.push("compare_file_remove", value: %{path: path})}
          remove_label={"Remove #{Path.basename(path)}"}
        >
          {ext_label(path)}
        </.chip>
        <.attachment :for={entry <- entries(@upload)} entry={entry} upload={@upload} />
        <.chip
          :if={@hidden > 0}
          id={"#{@id}-more"}
          aria-expanded="false"
          phx-click={
            JS.toggle_attribute({"data-open", ""}, to: "##{@id}-attachments")
            |> JS.toggle_attribute({"aria-expanded", "true", "false"})
          }
        >
          <span class="kc-more-shut">+{@hidden} more</span>
          <span class="kc-more-open">Show less</span>
        </.chip>
      </div>
      <.notice :for={err <- @upload_errors} tone="fail">
        {upload_error(err)}
      </.notice>
      <.notice
        :for={entry <- entries(@upload)}
        :if={@upload && upload_errors(@upload, entry) != []}
        tone="fail"
      >
        {entry.client_name}: {Enum.map_join(upload_errors(@upload, entry), ", ", &upload_error/1)}
      </.notice>
      <.held_notice :if={@held} held={@held} attachments={@attachments} />
      <p :if={@snapshots != []} class="kc-footnote">
        {ChatOnly.agent_name()} gets {if length(@snapshots) == 1, do: "this view", else: "these views"} with the camera angle and what's selected.
      </p>
      <div class="kc-compose-row">
        <label
          class="kc-attach"
          aria-label={@attach_label}
          title={@attach_label}
        >
          <.glyph name="hero-plus" class="size-6" />
          <.live_file_input :if={@upload} upload={@upload} class="sr-only" />
        </label>
        <div class="kc-field">
          <textarea
            id={@id}
            name="text"
            phx-debounce="400"
            phx-hook=".Composer"
            data-project={Map.get(@project, :id)}
            data-held={@held && @held.id}
            data-speculate={to_string(@speculate)}
            rows="1"
            enterkeyhint="send"
            aria-label="Message"
            placeholder={@placeholder}
          >{@form[:text].value}</textarea>
          <.button
            :if={Clay.Proposals.enabled?() && is_nil(Map.get(@project, :parent_id))}
            id={"#{@id}-compare"}
            variant="plain"
            size="sm"
            class="hidden sm:inline-flex"
            phx-click={JS.dispatch("clay:compare", to: "##{@id}")}
            title="Ask several agents for proposals"
          >
            Compare
          </.button>
          <.icon_button
            :if={Clay.Proposals.enabled?() && is_nil(Map.get(@project, :parent_id))}
            id={"#{@id}-compare-mobile"}
            icon="hero-scale"
            label="Compare"
            size="sm"
            variant="plain"
            class="sm:hidden"
            phx-click={JS.dispatch("clay:compare", to: "##{@id}")}
          />
          <button
            :if={@running}
            type="button"
            id={"#{@id}-stop"}
            class="kc-stop"
            phx-click={
              JS.set_attribute({"data-stopping", ""}, to: "##{@id}-form")
              |> JS.push("stop")
            }
            aria-label={if @stopping, do: "Stopping", else: "Stop"}
            aria-busy={@stopping && "true"}
            disabled={@stopping}
            title={if @stopping, do: "Stopping", else: "Stop"}
          >
            <span class="kc-stop-square"></span>
            <span class="kc-stop-pending" role="status">
              <span class="k-ring k-ring-sm k-ring-spin" data-tone="current" aria-hidden="true">
              </span>
              Stopping
            </span>
          </button>
          <button
            type="submit"
            id={"#{@id}-send"}
            class="kc-send"
            aria-label={send_label(@running, @steers)}
            title={send_label(@running, @steers)}
          >
            <.glyph name="hero-arrow-up-mini" class="size-5" />
          </button>
        </div>
      </div>
      <p :if={@running && @steers} class="kc-footnote kc-queued">
        The agent reads this at its next step.
        <button
          type="submit"
          id={"#{@id}-queue-send"}
          name="then"
          value="queue"
          class="kc-stop-send"
        >
          Queue instead
        </button>
        <button
          :if={!@stopping}
          type="submit"
          id={"#{@id}-stop-send"}
          name="then"
          value="stop"
          class="kc-stop-send"
        >
          Interrupt &amp; send
        </button>
      </p>
      <p :if={@running && !@steers} class="kc-footnote kc-queued">
        Sends when this turn ends.
        <button
          :if={!@stopping}
          type="submit"
          id={"#{@id}-stop-send"}
          name="then"
          value="stop"
          class="kc-stop-send"
        >
          Interrupt &amp; send
        </button>
      </p>
      <p
        id={"#{@id}-delivery"}
        phx-update="ignore"
        data-delivery-note
        hidden
        class="kc-footnote kc-queued"
        role="status"
      >
      </p>
    </.form>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".Composer">
      import {composerDelivery} from "@/js/composer_delivery"

      // Grows with the text up to five lines; Enter sends with a hardware keyboard (Shift+Enter
      // is a new line; on a touch keyboard Enter is a new line). A pasted image (a screenshot,
      // a photo copied from Photos or a web page) joins the attachments as if picked with +.
      // Every clipboard image is called image.png, so each gets a name of its own.
      export default {
        mounted() {
          const el = this.el
          this.fit = () => {
            el.style.height = "auto"
            const max = parseFloat(getComputedStyle(el).lineHeight) * 5 + 16
            el.style.height = Math.min(el.scrollHeight, max) + "px"
            el.form.toggleAttribute("data-typed", el.value.trim() !== "")
          }
          this.speculate = () => {
            if (el.dataset.speculate === "true" && el.value.trim() !== "" && !this.speculated) {
              this.speculated = true
              this.pushEvent("sandbox_keystroke", {})
            }
          }
          el.addEventListener("clay:compare", () => this.pushEvent("compare_request", {text: el.value}))
          el.addEventListener("input", this.speculate)
          el.addEventListener("input", this.fit)
          el.addEventListener("keydown", e => {
            const touch = window.matchMedia("(pointer: coarse)").matches
            if (e.key === "Enter" && !e.shiftKey && !e.isComposing && !touch) {
              e.preventDefault()
              el.form.requestSubmit()
            }
          })
          // The field clears when the server says the message went out: a Send while a file is
          // still uploading waits for it, and the form is read only then. On a phone the keyboard
          // drops after sending, so the sheet settles back to medium and you watch the model
          // change; on desktop the field keeps its focus.
          this.handleEvent("composer:idle", () => this.js().removeAttribute(el.form, "data-stopping"))
          this.handleEvent("composer:sent", () => {
            this.handoff = null
            composerDelivery.confirm(el)
            el.value = ""
            this.speculated = false
            this.fit()
            window.dispatchEvent(new CustomEvent("clay:composer-sent"))
            if (!window.matchMedia("(min-width: 1024px)").matches) el.blur()
          })
          this.handleEvent("composer:not_sent", () => {
            this.handoff = null
            composerDelivery.confirm(el)
          })
          el.addEventListener("paste", e => {
            const pasted = [...(e.clipboardData?.items || [])]
              .filter(item => item.kind === "file")
              .map(item => item.getAsFile())
              .filter(Boolean)
            if (pasted.length === 0) return
            if (!e.clipboardData.types.includes("text/plain")) e.preventDefault()
            const stamp = Date.now()
            const files = pasted.map((file, i) => {
              if (file.type.startsWith("image/") && (!file.name || file.name === "image.png")) {
                const ext = (file.type.split("/")[1] || "png").replace("jpeg", "jpg")
                return new File([file], `pasted_${stamp}_${i + 1}.${ext}`, {type: file.type})
              }
              return file
            })
            this.upload("attach", files)
          })
          // Files dropped anywhere on the page, the stage included, join the attachments, unless
          // they land on a drop target of their own (this form, Media's tile, the Texture panel),
          // which LiveView fills. The field lights up while files are over the page; dragover
          // repeats, so when it stops the drag has left. A drop on another tab opens Talk.
          const dragging = e => [...(e.dataTransfer?.types || [])].includes("Files")
          const ownTarget = e => e.target instanceof Element && e.target.closest("[phx-drop-target]")
          this.js().ignoreAttributes(el.form, ["data-dropping"])
          this.onDragOver = e => {
            if (!dragging(e)) return
            e.preventDefault()
            el.form.toggleAttribute("data-dropping", !ownTarget(e))
            clearTimeout(this.dragEnd)
            this.dragEnd = setTimeout(() => el.form.removeAttribute("data-dropping"), 150)
          }
          this.onDrop = e => {
            if (!dragging(e)) return
            el.form.removeAttribute("data-dropping")
            const files = [...e.dataTransfer.files]
            if (ownTarget(e) || files.length === 0) return
            e.preventDefault()
            this.upload("attach", files)
            if (!el.checkVisibility()) this.pushEvent("tab", {tab: "chat"})
          }
          // The /design catalog draws the composer with no upload.
          if (el.form.querySelector("input[type=file]")) {
            window.addEventListener("dragover", this.onDragOver)
            window.addEventListener("drop", this.onDrop)
          }
          // A claim or an example that starts a sentence leaves the caret after it.
          this.handleEvent("composer:focus", ({detent}) => {
            el.focus({preventScroll: true})
            el.setSelectionRange(el.value.length, el.value.length)
            // Focus normally expands to large; a plugin handoff settles at medium.
            if (detent === "medium" && !window.matchMedia("(min-width: 1024px), (min-width: 640px) and (orientation: landscape)").matches) {
              document.getElementById("project-sheet")?.dispatchEvent(new CustomEvent("k:set-detent", {detail: {detent: "medium"}}))
            }
          })
          // A request sent from the projects page with files arrives as a handoff
          // (ProjectsLive): the project holds its text, and the files join the attachments
          // here. The server says when they're up, so it sends as if it had been typed here. A
          // Send already waiting on the uploads goes by itself. A rejoin drops the uploads, so
          // the hook keeps the files and hands them off again for as long as the server holds
          // the message. Taking a file off by hand ends it. A full page load loses the files,
          // and the server says so.
          this.handleEvent("composer:send", () => {
            if (!el.form.classList.contains("phx-submit-loading")) el.form.requestSubmit()
          })
          this.handleEvent("composer:retry", () => this.handOff())
          el.form.addEventListener("submit", () => { if (this.handoff) this.handoff.submitted = true })
          el.form.addEventListener("click", e => {
            if (e.target.closest(".k-chip-remove")) this.handoff = null
          })
          if (window.clayHandoff?.project === el.dataset.project) {
            this.handoff = window.clayHandoff
            window.clayHandoff = null
          }
          this.fit()
          composerDelivery.recover(el)
          this.resume()
        },
        reconnected() {
          if (!this.held()) composerDelivery.recover(this.el)
          this.resume()
        },
        destroyed() {
          window.removeEventListener("dragover", this.onDragOver)
          window.removeEventListener("drop", this.onDrop)
          clearTimeout(this.dragEnd)
          // Leaving mid-upload keeps the files for coming back to this project.
          if (this.handoff && !this.handoff.submitted) window.clayHandoff = this.handoff
        },
        held() { return !!this.handoff?.files.length && this.handoff.request === this.el.dataset.held },
        resume() {
          if (this.el.dataset.held) this.handOff()
          else this.handoff = null
        },
        // Fresh File objects: the uploader skips files it already tracks, and a rejoin leaves
        // the old ones marked as uploading.
        handOff() {
          if (!this.held()) return this.pushEvent("held_missing", {})
          const files = this.handoff.files.map(f => new File([f], f.name, {type: f.type}))
          this.pushEvent("send_when_attached", {request: this.handoff.request, text: this.el.value, count: files.length})
          this.upload("attach", files)
        },
        // The server can set the text too (a plugin's example chip), which fires no input event.
        updated() {
          this.fit()
          composerDelivery.refresh(this.el)
        }
      }
    </script>
    """
  end

  attr :held, :map, required: true
  attr :attachments, :integer, required: true

  defp held_notice(%{held: %{state: :stalled}} = assigns) do
    ~H"""
    <.notice id="held-notice" tone="warn" title={"#{held_files(@held)} not uploaded yet"}>
      Your message is saved. It sends when the upload finishes.
      <div class="mt-2 flex flex-wrap gap-2">
        <.button id="held-retry" size="sm" phx-click="held_retry">Try again</.button>
        <.button :if={@held.text != ""} id="held-send" size="sm" variant="plain" phx-click="held_send">
          Send without {them(@held)}
        </.button>
      </div>
    </.notice>
    """
  end

  # A file added since takes the lost one's place, and Send works as usual.
  defp held_notice(%{held: %{state: :missing}, attachments: 0} = assigns) do
    ~H"""
    <.notice id="held-notice" tone="warn" title={"#{held_files(@held)} didn't arrive"}>
      {if @held.text == "",
        do: "Nothing was sent. Add #{them(@held)} again with +.",
        else: "Your message wasn't sent. Add #{them(@held)} again with +, or send it as it is."}
      <div :if={@held.text != ""} class="mt-2">
        <.button id="held-send" size="sm" phx-click="held_send">Send without {them(@held)}</.button>
      </div>
    </.notice>
    """
  end

  defp held_notice(%{held: %{state: :unsent}} = assigns) do
    ~H"""
    <.notice id="held-notice" tone="warn" title="Couldn't confirm your message went out">
      Check the conversation before you send it again.
    </.notice>
    """
  end

  defp held_notice(assigns), do: ~H""

  defp held_files(%{files: [name]}), do: name
  defp held_files(%{files: files}), do: "#{length(files)} files"

  defp them(%{files: [_]}), do: "it"
  defp them(_held), do: "them"

  defp entries(nil), do: []
  defp entries(upload), do: upload.entries

  attr :entry, :any, required: true
  attr :upload, :any, default: nil

  # A file waiting to send: a photo shows itself; a video or a scan shows its kind.
  # Chrome can't draw a HEIC, so one shows the photo icon until it's a JPEG.
  defp attachment(assigns) do
    errs = if assigns.upload, do: upload_errors(assigns.upload, assigns.entry), else: []
    %{client_name: name, client_type: type} = assigns.entry

    assigns =
      assign(assigns,
        errors: errs,
        image?: photo?(name, type) and not Clay.Pipeline.heic?(name),
        progress:
          if(errs == [] and assigns.entry.progress < 100, do: assigns.entry.progress / 100)
      )

    ~H"""
    <.chip
      variant="attachment"
      thumb={@image? and !@progress and @errors == []}
      progress={@progress}
      icon={
        cond do
          @errors != [] -> "hero-exclamation-circle-mini"
          !@image? and !@progress -> kind_icon(@entry)
          true -> nil
        end
      }
      on_remove={JS.push("cancel_upload", value: %{ref: @entry.ref, name: "attach"})}
      remove_label={"Remove #{@entry.client_name}"}
    >
      <:leading :if={@image? and !@progress and @errors == []}>
        <.live_img_preview entry={@entry} />
      </:leading>
      {if @errors != [], do: "#{@entry.client_name} (failed)", else: kind_label(@entry)}
    </.chip>
    """
  end

  defp upload_error(:too_large), do: "File is too large."
  defp upload_error(:not_accepted), do: "File type is not accepted."
  defp upload_error(:too_many_files), do: "Too many files at once."
  defp upload_error(%{reason: reason}) when is_binary(reason), do: reason
  defp upload_error(err), do: "Upload failed (#{inspect(err)})."

  @doc """
  Whether a file is a photo, by its MIME type, or by its extension when the
  browser gives none (macOS often sends HEIC with an empty type).
  """
  def photo?(name, type),
    do: String.starts_with?(type, "image/") or Clay.Uploads.image_type?(name)

  @doc "An attachment's icon on its chip, for when it shows no picture."
  def kind_icon(entry) do
    cond do
      photo?(entry.client_name, entry.client_type) -> "hero-photo-mini"
      String.starts_with?(entry.client_type, "video/") -> "hero-video-camera-mini"
      true -> "hero-cube-mini"
    end
  end

  @doc "What an attachment is, in a word or two: Photo, Video, or the file's kind (STL, STEP)."
  def kind_label(entry) do
    cond do
      photo?(entry.client_name, entry.client_type) -> "Photo"
      String.starts_with?(entry.client_type, "video/") -> "Video"
      true -> ext_label(entry.client_name)
    end
  end

  defp ext_label(name) do
    case name |> Path.extname() |> String.trim_leading(".") |> String.upcase() do
      "" -> "File"
      ext -> ext
    end
  end

  ## Pending / steering queue

  attr :items, :list, default: []
  attr :running, :boolean, default: false
  attr :stopping, :boolean, default: false
  attr :steers, :boolean, default: false
  attr :editing_id, :string, default: nil
  attr :edit_form, :any, default: nil

  @doc "Editable, cancellable queue of pending and in-flight follow-up messages."
  def pending_queue(assigns) do
    ~H"""
    <div :if={@items != []} id="pending-queue" class="kc-queue" aria-label="Queued messages">
      <div class="kc-queue-head">
        <span class="kc-queue-title">
          {if length(@items) == 1, do: "Pending message", else: "Pending messages (#{length(@items)})"}
        </span>
        <span :if={!@running && Enum.any?(@items, & &1.paused)} class="kc-queue-paused">
          Paused after Stop
        </span>
      </div>
      <ul class="kc-queue-list">
        <li
          :for={item <- @items}
          id={"queued-item-#{item.id}"}
          class="kc-queue-item"
          data-state={item.state}
          data-paused={to_string(item.paused)}
        >
          <%= if @editing_id == item.id do %>
            <.form
              for={@edit_form}
              id={"queued-edit-form-#{item.id}"}
              phx-submit="queue_save"
              class="kc-queue-edit"
            >
              <input type="hidden" name="message_id" value={item.id} />
              <textarea
                id={"queued-edit-input-#{item.id}"}
                name="text"
                rows="2"
                aria-label="Edit queued message"
              >{@edit_form[:text].value}</textarea>
              <div class="kc-queue-actions">
                <button
                  type="submit"
                  id={"queued-save-#{item.id}"}
                  class="kc-queue-btn kc-queue-btn-primary"
                >
                  Save
                </button>
                <button
                  type="button"
                  id={"queued-edit-cancel-#{item.id}"}
                  class="kc-queue-btn"
                  phx-click="queue_cancel_edit"
                >
                  Cancel
                </button>
              </div>
            </.form>
          <% else %>
            <div class="kc-queue-body">
              <span class="kc-queue-badge" data-state={item.state}>
                {queue_badge(item)}
              </span>
              <p class="kc-queue-text">{item.text}</p>
            </div>
            <div :if={item.state != :sending} class="kc-queue-actions">
              <button
                type="button"
                id={"queued-edit-#{item.id}"}
                class="kc-queue-btn"
                phx-click="queue_edit"
                phx-value-id={item.id}
              >
                Edit
              </button>
              <button
                :if={@running && !@stopping && @steers}
                type="button"
                id={"queued-steer-#{item.id}"}
                class="kc-queue-btn kc-queue-btn-primary"
                phx-click="queue_steer"
                phx-value-id={item.id}
              >
                Steer now
              </button>
              <button
                :if={!@stopping}
                type="button"
                id={"queued-send-now-#{item.id}"}
                class="kc-queue-btn kc-queue-btn-primary"
                phx-click="queue_send_now"
                phx-value-id={item.id}
              >
                {if @running, do: "Interrupt & send", else: "Send now"}
              </button>
              <button
                type="button"
                id={"queued-cancel-#{item.id}"}
                class="kc-queue-btn kc-queue-btn-danger"
                phx-click="queue_cancel"
                phx-value-id={item.id}
                aria-label="Cancel queued message"
              >
                Cancel
              </button>
            </div>
          <% end %>
        </li>
      </ul>
    </div>
    """
  end

  defp queue_badge(%{state: :sending}), do: "Sending…"
  defp queue_badge(%{state: :declined}), do: "Not taken"
  defp queue_badge(%{paused: true}), do: "Paused"
  defp queue_badge(_item), do: "Queued"

  ## Suggestions

  attr :suggestions, :list, required: true, doc: "suggestions/1"

  @doc "Up to three suggestion chips above the composer; they hide while you type."
  def suggestions(assigns) do
    ~H"""
    <div :if={@suggestions != []} id="quick-prompts" class="kc-suggestions" aria-label="Suggestions">
      <%= for s <- @suggestions do %>
        <.chip
          :if={s.kind == :quick}
          id={s[:id]}
          variant="suggestion"
          icon={s[:icon]}
          phx-click="quick"
          phx-value-prompt={s.prompt}
        >
          {s.label}
        </.chip>
        <.chip
          :if={s.kind == :js}
          id={s[:id]}
          variant="suggestion"
          icon={s[:icon]}
          phx-click={s.js}
        >
          {s.label}
        </.chip>
      <% end %>
    </div>
    """
  end

  @doc """
  The suggestions for the project as it is, at most three (DESIGN.md 7.3):
  where to start in an empty project, the photos or the reference when there
  are some, and next steps once there is a model. `state` has `objects`,
  `photos` (a count), `reference?`, `params?` and optionally `stopped?`, when
  Clay stopped the last turn: Continue comes first then. Hosted, a template
  and a texture are asked for in the chat, since edits go through it.
  """
  def suggestions_for(%{stopped?: true} = state) do
    continue = %{
      kind: :quick,
      id: "quick-continue",
      label: "Continue",
      prompt: "Continue where you left off.",
      icon: "hero-play-mini"
    }

    Enum.take([continue | suggestions_for(%{state | stopped?: false})], 3)
  end

  def suggestions_for(state) do
    # Laser parts are flat sheets: no textures, and they cut rather than print.
    laser? = Enum.any?(state.objects, &(&1.role == "part" and is_map(Map.get(&1, :laser))))
    parts? = Enum.any?(state.objects, &(&1.role == "part" and is_nil(Map.get(&1, :laser))))
    chat_only? = ChatOnly.on?()

    cond do
      state.objects == [] and state.reference? ->
        [quick("Model the reference"), quick("Compare to the reference")]

      state.objects == [] and state.photos > 0 ->
        [quick("Model it from my photos", "hero-photo-mini"), describe()]

      state.objects == [] ->
        [
          describe(),
          %{
            kind: :js,
            id: "quick-photos",
            label: "Photograph it",
            icon: "hero-camera-mini",
            js: JS.dispatch("click", to: "#composer-form .kc-attach input")
          },
          if(chat_only?,
            do: quick("Start from a template", "hero-squares-plus-mini"),
            else: %{
              kind: :js,
              id: "quick-template",
              label: "Start from a template",
              icon: "hero-squares-plus-mini",
              js:
                JS.push("sheet", value: %{sheet: "add"})
                |> JS.push("add_mode", value: %{mode: "part"})
            }
          )
        ]

      true ->
        [
          (parts? and chat_only?) && quick("Texture a part", "hero-squares-2x2-mini"),
          (parts? and !chat_only?) &&
            %{
              kind: :js,
              id: "quick-texture",
              label: "Texture a part",
              icon: "hero-squares-2x2-mini",
              js: JS.push("texture_open")
            },
          laser? && quick("Check it cuts"),
          (parts? or not laser?) && quick("Make it printable"),
          state.params? && quick("Explain the settings"),
          state.reference? && quick("Compare to the reference")
        ]
        |> Enum.filter(& &1)
    end
    |> Enum.take(3)
  end

  defp quick(prompt, icon \\ nil), do: %{kind: :quick, label: prompt, prompt: prompt, icon: icon}

  defp describe,
    do: %{
      kind: :js,
      id: "quick-describe",
      label: "Describe it",
      icon: "hero-pencil-mini",
      js: JS.focus(to: "#composer")
    }

  @doc "The composer's placeholder for the moment."
  def placeholder(%{question: %{}}), do: "Or type your own answer"
  def placeholder(%{snapshots: [_ | _]}), do: "What should change here?"
  def placeholder(%{running: true}), do: "Ask for another change"
  def placeholder(%{objects: []}), do: "Describe what you want to make"
  def placeholder(_state), do: "Ask for a change"

  defp send_label(true, true), do: "Send to the running turn"
  defp send_label(true, false), do: "Send after this turn"
  defp send_label(false, _steers), do: "Send"
end
