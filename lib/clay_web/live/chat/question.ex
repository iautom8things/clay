defmodule ClayWeb.Chat.Question do
  @moduledoc """
  The agent's questions (DESIGN.md 5.7, docs/AGENT.md): the open one pinned
  between the transcript and the composer, with picture options in a
  wrapping row and text options as list rows; and an answered one in the
  transcript as a compact "You chose ..." row. Tapping an option sends its
  label with the `answer` event; Dismiss sends `dismiss_question`.
  """
  use ClayWeb, :html

  alias ClayWeb.ChatComponents

  @doc "A question's options: `%{label, detail, image?, url}` each."
  def options(question, project) do
    Enum.map(question["options"] || [], &option(&1, project))
  end

  # An option is a label, or a map with a label and an optional image and detail.
  defp option(%{"label" => label} = opt, project) do
    image = opt["image"]

    %{
      label: to_string(label),
      detail: opt["detail"],
      image?: is_binary(image),
      url: is_binary(image) && ChatComponents.image_url(project, image)
    }
  end

  defp option(label, _project),
    do: %{label: to_string(label), detail: nil, image?: false, url: nil}

  @doc "Whether the question offers no options, so its answer is typed."
  def free_text?(question), do: (question["options"] || []) == []

  @doc "Whether `text` is one of the question's option labels."
  def picked?(nil, _text), do: false

  def picked?(question, text) do
    text = String.trim(text || "")
    Enum.any?(question["options"] || [], &(label(&1) == text))
  end

  defp label(%{"label" => label}), do: to_string(label)
  defp label(label), do: to_string(label)

  defp answered_state(pick, answer, question) do
    cond do
      pick -> "picked"
      answer -> "typed"
      question["dismissed"] -> "dismissed"
      question["passed"] -> "passed"
      true -> "skipped"
    end
  end

  attr :question, :map, required: true
  attr :project, :any, required: true
  attr :id, :string, default: "open-question"
  attr :value, :map, default: %{}, doc: "extra values sent with the answer event"
  attr :dismissable, :boolean, default: false, doc: "offers Dismiss, which closes it unanswered"
  slot :inner_block, doc: "drawn under the options, such as a field for a typed answer"

  @doc """
  The question waiting for an answer, pinned above the composer. Picture
  options wrap across rows (3:2 pictures, label and detail under each);
  the rest are list rows. A tap marks the option at once and sends it.
  A Compare card shows a contender's question with its own `id`, names the
  proposal in `value` and puts its own answer field in the inner block.
  """
  def open_question(assigns) do
    {pictures, rows} =
      assigns.question |> options(assigns.project) |> Enum.split_with(& &1.image?)

    assigns = assign(assigns, pictures: pictures, rows: rows)

    ~H"""
    <section
      id={@id}
      class="kc-question"
      phx-hook=".Question"
      aria-labelledby={@id <> "-text"}
    >
      <div class="kc-question-head">
        <h2 id={@id <> "-text"} class="kc-question-q">{@question["text"]}</h2>
        <.icon_button
          :if={@dismissable}
          id={@id <> "-dismiss"}
          icon="hero-x-mark"
          label="Dismiss"
          size="sm"
          variant="gray"
          class="kc-question-dismiss"
          phx-click="dismiss_question"
          phx-value-question={@question["id"]}
        />
      </div>
      <div :if={@pictures != []} class="kc-picks" data-picks>
        <div :for={opt <- @pictures} class="kc-pick">
          <button
            type="button"
            class="kc-pick-hit"
            phx-click={answer(@value)}
            phx-value-answer={opt.label}
          >
            <span class="kc-pick-pic">
              <img :if={opt.url} src={opt.url} alt="" />
              <.glyph :if={!opt.url} name="hero-photo" class="size-6" />
              <span class="kc-pick-check"><.glyph name="hero-check-mini" class="size-4" /></span>
            </span>
            <span class="kc-pick-label">{opt.label}</span>
            <span :if={opt.detail} class="kc-pick-detail">{opt.detail}</span>
          </button>
          <button
            :if={opt.url}
            type="button"
            class="kc-pick-zoom"
            aria-label={"See #{opt.label} larger"}
            phx-click={ClayWeb.Project.ChatPanel.view_image(opt.url, opt.label)}
          >
            <.glyph name="hero-arrows-pointing-out-mini" class="size-4" />
          </button>
        </div>
      </div>
      <div :if={@rows != []} class="kc-question-rows">
        <.list_row
          :for={opt <- @rows}
          title={opt.label}
          subtitle={opt.detail}
          wrap_title
          chevron
          class="kc-option"
          phx-click={answer(@value)}
          phx-value-answer={opt.label}
        />
      </div>
      {render_slot(@inner_block)}
    </section>
    <%!-- The card is pinned, so it needs no scrolling into view. When a new question
         replaces it (chat:question) or it mounts, the card glows once, so the change is seen. --%>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".Question">
      export default {
        mounted() {
          this.handleEvent("chat:question", () => this.arrive())
          this.arrive()
        },
        arrive() {
          this.el.querySelectorAll(".is-picked").forEach(b => b.classList.remove("is-picked"))
          this.el.classList.remove("is-new")
          void this.el.offsetWidth
          this.el.classList.add("is-new")
        }
      }
    </script>
    """
  end

  defp answer(value), do: JS.push("answer", value: value) |> JS.add_class("is-picked")

  attr :question, :map, required: true
  attr :project, :any, required: true

  @doc """
  An answered question in the transcript: the picked picture as a 28 px
  thumbnail and "You chose X", standing in for the reply bubble. An answer in
  your own words shows the question, and your bubble follows it; a question
  the agent replaced before an answer reads "Asked again", one the person
  dismissed reads "Dismissed", and one the next turn went past reads "Not
  answered". A tap shows the question and every option, the picked one checked.
  """
  def answered(assigns) do
    options = options(assigns.question, assigns.project)
    answer = assigns.question["answer"]
    pick = Enum.find(options, &(&1.label == answer))
    state = answered_state(pick, answer, assigns.question)
    assigns = assign(assigns, options: options, answer: answer, pick: pick, state: state)

    ~H"""
    <details
      id={"question-#{@question["id"]}"}
      class="kc-answered"
      data-state={@state}
      phx-mounted={JS.ignore_attributes(["open"])}
    >
      <summary>
        <span :if={@pick && @pick.url} class="kc-answered-thumb">
          <img src={@pick.url} alt="" />
        </span>
        <span :if={!(@pick && @pick.url)} class="kc-answered-glyph">
          <.glyph
            name={
              case @state do
                "picked" -> "hero-check-micro"
                "typed" -> "hero-chat-bubble-left-micro"
                "dismissed" -> "hero-x-mark-micro"
                "passed" -> "hero-minus-micro"
                "skipped" -> "hero-arrow-path-micro"
              end
            }
            class="size-3.5"
          />
        </span>
        <span class="kc-answered-text">
          <%= case @state do %>
            <% "picked" -> %>
              You chose <b>{@pick.label}</b>
            <% "typed" -> %>
              {@question["text"]}
            <% "dismissed" -> %>
              Dismissed: {@question["text"]}
            <% "passed" -> %>
              Not answered: {@question["text"]}
            <% "skipped" -> %>
              Asked again: {@question["text"]}
          <% end %>
        </span>
        <.glyph name="hero-chevron-right-micro" class="kc-answered-chev size-4" />
      </summary>
      <div class="kc-answered-more">
        <p class="kc-answered-q">{@question["text"]}</p>
        <ul>
          <li
            :for={opt <- @options}
            data-answer={opt.label}
            data-picked={to_string(opt.label == @answer)}
          >
            <.glyph
              name={
                if opt.label == @answer, do: "hero-check-circle-mini", else: "hero-minus-small-mini"
              }
              class="size-4"
            />
            <span>{opt.label}</span>
          </li>
        </ul>
      </div>
    </details>
    """
  end
end
