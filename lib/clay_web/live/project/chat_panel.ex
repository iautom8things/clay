defmodule ClayWeb.Project.ChatPanel do
  @moduledoc """
  The Chat segment of the project page (DESIGN.md 7.3): the transcript, the
  turn in progress, and the dock under it with the open question, a render
  error, suggestions and the composer.

  The transcript sticks to the bottom while you are there; scrolled up, new
  content shows a "Jump to latest" button instead of pulling you down. A tap
  on a picture opens it in a sheet with pinch zoom.
  """
  use ClayWeb, :html

  alias ClayWeb.ChatComponents
  alias ClayWeb.Chat.{Cards, Composer, Question, Turn}

  @doc "Opens a picture (and its caption) in the chat's picture sheet, in the browser."
  def view_image(url, caption) do
    JS.set_attribute({"src", url || ""}, to: "#chat-image-full")
    |> JS.set_attribute({"data-caption", caption || ""}, to: "#chat-image-caption")
    |> show_sheet("chat-image-sheet")
  end

  attr :jobs, :list, default: []
  attr :rendering, :boolean, default: false
  attr :choice_data, :map, default: nil
  attr :running_choice, :map, default: nil
  attr :agent_switch_pending, :boolean, default: false
  attr :visible, :boolean, default: true
  attr :chat, :any, required: true, doc: "the :chat stream"
  attr :project, :any, required: true
  attr :compare_images, :list, default: []
  attr :compare_files, :list, default: []
  attr :objects, :list, default: []
  attr :hide_starters, :boolean, default: false
  attr :agent, :atom, default: :idle
  attr :draft, :string, default: ""
  attr :turn, :map, default: nil, doc: "the turn running now (ClayWeb.Chat.Turn)"
  attr :activity, :map, default: nil, doc: "what it is doing this moment (Clay.Agent.Activity)"
  attr :thinking_since, :string, default: nil, doc: "set from the moment a message is sent"

  attr :last_reply, :string,
    default: nil,
    doc: "the newest reply's first line, for the peek detent"

  attr :open_question, :map, default: nil
  attr :template_offer, :boolean, default: false, doc: "a template offer waits for a choice"
  attr :stopped, :boolean, default: false, doc: "Clay stopped the last turn; offer Continue"
  attr :render_error, :string, default: nil
  attr :form, :any, required: true
  attr :held, :map, default: nil, doc: "a first message not sent yet"
  attr :upload, :any, required: true
  attr :snapshots, :list, default: []
  attr :photos, :integer, default: 0
  attr :reference, :boolean, default: false
  attr :params, :boolean, default: false, doc: "the model has parameters to tune"
  attr :allowance, :map, default: nil
  attr :hide_usage, :boolean, default: false
  attr :allowance_pause, :map, default: nil
  attr :allowance_estimate, :any, default: nil
  attr :pending_queue, :list, default: []
  attr :editing_queued_id, :string, default: nil
  attr :edit_queued_form, :any, default: nil

  def panel(assigns) do
    running = assigns.agent in [:running, :stopping]

    assigns =
      assign(assigns,
        names: Map.new(assigns.objects, &{&1.id, &1.name || Turn.humanize(&1.id)}),
        running: running,
        thinking: (running or assigns.thinking_since != nil) and is_nil(assigns.turn),
        suggestions:
          if(
            running or assigns.template_offer or assigns.open_question != nil or
              assigns.hide_starters,
            do: [],
            else:
              Composer.suggestions_for(%{
                objects: assigns.objects,
                photos: assigns.photos,
                reference?: assigns.reference,
                params?: assigns.params,
                stopped?: assigns.stopped
              })
          ),
        placeholder:
          Composer.placeholder(%{
            question: assigns.open_question,
            snapshots: assigns.snapshots,
            running: running,
            objects: assigns.objects
          })
      )

    ~H"""
    <div id="chat-panel" class={["kc-panel", !@visible && "hidden"]}>
      <div class="kc-scroll-wrap">
        <div id="chat" phx-hook=".ChatScroll" class="kc-scroll">
          <div id="chat-entries" phx-update="stream" class="kc-log">
            <div
              :for={{dom_id, e} <- @chat}
              id={dom_id}
              class="kc-item"
              data-kind={e["kind"]}
              hidden={ChatComponents.hidden?(e) || (@hide_usage && !is_nil(e["usage"]))}
            >
              <ChatComponents.entry entry={e} project={@project} names={@names} />
            </div>
          </div>
          <div id="chat-empty" class="kc-empty">
            <.empty_state icon="k-clay" title="Start with a description or photos">
              <%= if Clay.Local.enabled?() do %>
                Say what it's for and roughly how big. A photo gives a rough 3D reference.
              <% else %>
                Say what it's for and roughly how big. For a 3D reference, add 8 or more photos all
                around it; one photo gives a rough guess.
              <% end %>
            </.empty_state>
          </div>
          <div id="operation-entries" class="shell-operation-entries" aria-live="polite">
            <ClayWeb.Project.Stage.job_entries jobs={@jobs} names={@names} />
            <.notice :if={@rendering} id="job-render" tone="note">Rendering</.notice>
            <Cards.render_error :if={@render_error} error={@render_error} names={@names} />
          </div>
          <div :if={@draft != ""} id="chat-draft" class="kc-agent kc-draft" phx-no-format><span id="chat-draft-base">{@draft}</span><span id="chat-draft-stream" phx-hook=".ChatDraft" phx-update="ignore"></span><span class="kc-caret"></span></div>
          <script :type={Phoenix.LiveView.ColocatedHook} name=".ChatDraft">
            export default {
              mounted() {
                this.handleEvent("chat:draft_delta", ({text}) => {
                  if (text) this.el.append(document.createTextNode(text))
                })
                this.handleEvent("chat:draft_reset", () => {
                  this.el.textContent = ""
                })
              }
            }
          </script>
          <Turn.thinking
            :if={@thinking and @draft == ""}
            id="chat-thinking"
            since={@thinking_since}
            label={if @running, do: "Thinking", else: "Sending"}
            live={@activity}
          />
        </div>
        <button
          id="chat-jump"
          type="button"
          class="kc-jump glass"
          phx-update="ignore"
          data-shown="false"
          aria-label="Jump to latest"
        >
          <.glyph name="hero-arrow-down-mini" class="size-4" /> Latest
        </button>
      </div>

      <%!-- At the peek detent the transcript gives way to one line; a tap raises the sheet. --%>
      <button
        :if={peek_line(assigns)}
        type="button"
        class="kc-peek"
        phx-click={raise_sheet()}
      >
        <span :if={@open_question} class="kc-peek-dot" aria-hidden="true"></span>
        <span class="kc-peek-text">{peek_line(assigns)}</span>
      </button>

      <div class="kc-dock">
        <ClayWeb.AllowanceComponents.gauge :if={@allowance && @allowance.managed?} state={@allowance} />
        <ClayWeb.AllowanceComponents.read_only
          :if={@allowance && @allowance.read_only?}
          state={@allowance}
        />
        <ClayWeb.AllowanceComponents.pause
          :if={@allowance_pause && !(@allowance && @allowance.read_only?)}
          pause={@allowance_pause}
        />
        <ClayWeb.AllowanceComponents.estimate
          :if={@allowance_estimate}
          estimate={@allowance_estimate}
        />
        <Question.open_question
          :if={@open_question}
          question={@open_question}
          project={@project}
          dismissable
        />
        <Composer.suggestions
          :if={!(@allowance && @allowance.read_only?) && !@allowance_pause && !@allowance_estimate}
          suggestions={@suggestions}
        />
        <Composer.pending_queue
          :if={!(@allowance && @allowance.read_only?) && !@allowance_pause && !@allowance_estimate}
          items={@pending_queue}
          running={@running}
          stopping={@agent == :stopping}
          steers={Clay.Agent.steers?(@project)}
          editing_id={@editing_queued_id}
          edit_form={@edit_queued_form}
        />
        <Composer.composer
          :if={!(@allowance && @allowance.read_only?) && !@allowance_pause && !@allowance_estimate}
          compare_images={@compare_images}
          compare_files={@compare_files}
          form={@form}
          held={@held}
          upload={@upload}
          snapshots={@snapshots}
          project={@project}
          running={@running}
          stopping={@agent == :stopping}
          steers={Clay.Agent.steers?(@project)}
          speculate={Clay.Hosted.enabled?()}
          placeholder={@placeholder}
        />
        <ClayWeb.Project.Talk.agent_choice
          project={@project}
          choice_data={@choice_data}
          agent={@agent}
          running_choice={@running_choice}
          agent_switch_pending={@agent_switch_pending}
        />
      </div>
    </div>

    <script :type={Phoenix.LiveView.ColocatedHook} name=".ChatScroll">
      // The transcript stays at the bottom while you are there (new messages, a sheet detent
      // or the keyboard resizing it). Scrolled up, new content shows Jump to latest instead
      // of pulling you down. The ticking elapsed time is not new content.
      export default {
        mounted() {
          const el = this.el
          this.jump = document.getElementById("chat-jump")
          this.stick = true
          el.addEventListener("scroll", () => {
            this.stick = !!this.emptyIntro() || el.scrollHeight - el.scrollTop - el.clientHeight < 80
            if (this.stick) this.showJump(false)
          }, {passive: true})
          const ticking = m => {
            const node = m.target.nodeType === 1 ? m.target : m.target.parentElement
            return node && node.closest("[data-since]")
          }
          this.observer = new MutationObserver(list => {
            if (list.every(ticking)) return
            if (this.stick) this.toBottom()
            else this.showJump(true)
          })
          this.observer.observe(el, {childList: true, subtree: true, characterData: true})
          this.resize = new ResizeObserver(() => this.stick && this.toBottom())
          this.resize.observe(el)
          el.addEventListener("clay:job-reason", ({target}) => {
            if (!target.hidden) target.scrollIntoView({block: "nearest"})
          })
          this.jump?.addEventListener("click", () => {
            this.stick = true
            el.scrollTo({top: el.scrollHeight, behavior: "smooth"})
            this.showJump(false)
          })
          this.handleEvent("chat:bottom", () => { this.stick = true; this.toBottom() })
          this.toBottom()
        },
        showJump(on) { if (this.jump) this.jump.dataset.shown = on ? "true" : "false" },
        emptyIntro() {
          const empty = this.el.querySelector("#chat-empty")
          if (!empty || getComputedStyle(empty).display === "none" ||
              this.el.querySelector("#chat-draft, #chat-thinking, #operation-entries > *")) return null
          return empty.querySelector(".k-empty-title")
        },
        toBottom() {
          const el = this.el
          if (!el.clientHeight) return
          const title = this.emptyIntro()
          if (!title) { el.scrollTop = el.scrollHeight; return }
          // Short panels can scroll past the illustration, but keep the heading whole.
          el.scrollTop = 0
          const viewport = el.getBoundingClientRect(), heading = title.getBoundingClientRect()
          const inset = Math.min(parseFloat(getComputedStyle(el).paddingTop),
            Math.max(0, (el.clientHeight - heading.height) / 2))
          if (heading.bottom > viewport.bottom) el.scrollTop = Math.max(0, heading.top - viewport.top - inset)
          this.showJump(false)
        },
        destroyed() {
          this.observer.disconnect()
          this.resize.disconnect()
        }
      }
    </script>
    """
  end

  attr :render_error, :string, default: nil

  @doc """
  The chat's modal sheets: the picture sheet and the render log. The page
  renders them beside its other modal sheets, outside the chat's own sheet,
  so their scrim covers the header and the canvas chrome too.
  """
  attr :tz_offset, :integer, default: nil
  attr :pad, :any, default: nil
  attr :pad_items, :any, required: true
  attr :project, :map, required: true
  attr :names, :map, default: %{}

  attr :pad_comment_form, :any, default: nil
  attr :pad_comment_status, :any, default: nil
  attr :pad_comment_error, :string, default: nil
  attr :pad_commentable, :boolean, default: false

  def sheets(assigns) do
    ~H"""
    <ClayWeb.Chat.Pad.sheet
      pad={@pad}
      items={@pad_items}
      project={@project}
      names={@names}
      tz_offset={@tz_offset}
      comment_form={@pad_comment_form}
      comment_status={@pad_comment_status}
      comment_error={@pad_comment_error}
      commentable={@pad_commentable}
    />
    <.sheet id="chat-image-sheet" title="Picture" detents={[:large]} body_class="kc-image-body">
      <div id="chat-image-zoom" class="kc-zoom" phx-hook=".Zoom" phx-update="ignore">
        <img id="chat-image-full" alt="" />
      </div>
      <p id="chat-image-caption" class="kc-image-caption" data-caption=""></p>
    </.sheet>
    <Cards.render_log_sheet :if={@render_error} error={@render_error} />
    <script :type={Phoenix.LiveView.ColocatedHook} name=".Zoom">
      // Pinch (or a trackpad pinch, which arrives as ctrl+wheel) zooms the picture, a drag pans
      // it while zoomed, a double tap toggles 2.5x. A new picture starts unzoomed.
      export default {
        mounted() {
          const img = this.el.querySelector("img")
          const pts = new Map()
          let s = 1, x = 0, y = 0, from = null
          const clamp = (v, a, b) => Math.min(b, Math.max(a, v))
          const apply = () => {
            if (s <= 1) { s = 1; x = 0; y = 0 }
            img.style.transform = `translate(${x}px, ${y}px) scale(${s})`
          }
          const span = () => {
            const [a, b] = [...pts.values()]
            return b ? Math.hypot(a.x - b.x, a.y - b.y) : 0
          }
          const mid = () => {
            const ps = [...pts.values()]
            return {x: ps.reduce((t, p) => t + p.x, 0) / ps.length, y: ps.reduce((t, p) => t + p.y, 0) / ps.length}
          }
          const begin = () => { from = {s, x, y, d: span(), m: mid()} }
          this.el.addEventListener("pointerdown", e => {
            pts.set(e.pointerId, {x: e.clientX, y: e.clientY})
            this.el.setPointerCapture(e.pointerId)
            begin()
          })
          this.el.addEventListener("pointermove", e => {
            if (!pts.has(e.pointerId)) return
            pts.set(e.pointerId, {x: e.clientX, y: e.clientY})
            const m = mid()
            if (pts.size === 2 && from.d > 0) s = clamp(from.s * span() / from.d, 1, 5)
            if (s > 1) { x = from.x + m.x - from.m.x; y = from.y + m.y - from.m.y }
            apply()
          })
          const end = e => { pts.delete(e.pointerId); if (pts.size) begin(); apply() }
          this.el.addEventListener("pointerup", end)
          this.el.addEventListener("pointercancel", end)
          this.el.addEventListener("dblclick", () => { s = s > 1 ? 1 : 2.5; x = 0; y = 0; apply() })
          this.el.addEventListener("wheel", e => {
            if (!e.ctrlKey) return
            e.preventDefault()
            s = clamp(s * Math.exp(-e.deltaY / 100), 1, 5)
            apply()
          }, {passive: false})
          new MutationObserver(() => { s = 1; apply() }).observe(img, {attributes: true, attributeFilter: ["src"]})
        }
      }
    </script>
    """
  end

  defp peek_line(%{open_question: %{"text" => text}}) when is_binary(text), do: text
  defp peek_line(%{running: true}), do: "Working on it"
  defp peek_line(%{last_reply: line}), do: line

  # Client-only: the sheet's own detent event. A helper, so the parity scan (which reads
  # literal values in phx-click) doesn't take "medium" for a server event.
  defp raise_sheet,
    do: JS.dispatch("k:set-detent", to: "#project-sheet", detail: %{detent: "medium"})
end
