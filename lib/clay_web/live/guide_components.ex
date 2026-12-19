defmodule ClayWeb.GuideComponents do
  @moduledoc """
  Guide mode (docs/DESIGN.md 7.10, docs/ASSEMBLY.md 5.2): the assembly guide as
  a step view in the project sheet while the viewer plays the step. One notice
  says when the guide can't be trusted yet (not checked, problems, made before
  the last change); the step comes next, with its hardware and tools; a step
  player stays pinned at the bottom like a media player. The parts to buy and
  the downloads fold away below the steps. Hosted, checking and making the
  guide show disabled with `ClayWeb.ChatOnly`'s hint: the agent does both.
  """

  use ClayWeb, :html

  alias Clay.{Guide, Project}
  alias ClayWeb.ChatOnly

  attr :status, :map, required: true
  attr :step, :integer, default: 1
  attr :project, Project, required: true
  attr :jobs, :list, default: []

  def assemble_tab(assigns) do
    guide = assigns.status.guide
    steps = (guide && guide["steps"]) || []
    n = assigns.step |> max(1) |> min(max(length(steps), 1))

    assigns =
      assign(assigns,
        steps: steps,
        n: n,
        current: Enum.at(steps, n - 1),
        checking: progress(assigns.jobs, "assembly check"),
        making: progress(assigns.jobs, "guide"),
        chat_only: ChatOnly.on?()
      )

    ~H"""
    <div id="assemble" phx-hook=".GuidePanel" class="k-on-surface flex-1 min-h-0 flex flex-col">
      <.nav_bar title="Assembly guide" class="shrink-0">
        <:trailing>
          <.button id="guide-done" variant="plain" phx-click={leave()}>Done</.button>
        </:trailing>
      </.nav_bar>

      <div id="guide-body" class="flex-1 min-h-0 overflow-y-auto overscroll-contain">
        <div class="px-4 pt-1 pb-8 space-y-6">
          <.guide_notice
            status={@status}
            checking={@checking}
            making={@making}
            project={@project}
            chat_only={@chat_only}
          />
          <ChatOnly.hint_notice id="guide-chat-only" />

          <section :if={@current} id="guide-player" aria-live="polite" class="space-y-2">
            <p class="text-footnote text-label-2 font-medium">
              {step_label(@current, @n, length(@steps))}
            </p>
            <h3 id="guide-title" class="text-title-3">{@current["title"]}</h3>
            <p :if={@current["notes"] not in [nil, ""]} class="text-body text-label-2">
              {@current["notes"]}
            </p>
            <div
              :if={Guide.chips(@current) != [] or (@current["tools"] || []) != []}
              class="flex flex-wrap gap-2 pt-1"
            >
              <.chip :for={chip <- Guide.chips(@current)} icon="hero-cog-6-tooth-mini">
                {chip}
              </.chip>
              <.chip :for={tool <- @current["tools"] || []} icon="hero-wrench-screwdriver-mini">
                {tool}
              </.chip>
            </div>
          </section>

          <.empty_state
            :if={@status.guide == nil and @status.state != :unchecked}
            id="guide-empty"
            title="No assembly guide yet"
            icon="hero-book-open"
          >
            Clay writes one from the assembly check: which part goes where, in what order, with which screws.
            <:actions>
              <.button
                variant="filled"
                icon="hero-book-open"
                loading={not is_nil(@making)}
                data-job-progress={@making}
                disabled={not is_nil(@making) or @chat_only}
                phx-click="guide_make"
              >
                Make the guide
              </.button>
            </:actions>
          </.empty_state>

          <.group :if={@steps != []} id="guide-steps" header="All steps">
            <.list_row
              :for={{s, i} <- Enum.with_index(@steps, 1)}
              title={s["title"]}
              selected={i == @n}
              phx-click={pick(i)}
            >
              <:leading>
                <span class="guide-num" data-kind={s["kind"]} data-now={i == @n}>
                  <.glyph :if={s["kind"] == "check"} name="hero-check-mini" class="size-4" />
                  <span :if={s["kind"] != "check"}>{i}</span>
                </span>
              </:leading>
            </.list_row>
          </.group>

          <.group>
            <.disclosure
              id="guide-parts"
              title="Parts and hardware"
              subtitle={"#{count(length(@status.parts), "printed part")}, #{count(hardware_count(@status.bom), "thing")} to buy"}
              icon="hero-shopping-bag"
            >
              <div class="space-y-4 -mx-4 -mb-3.5">
                <div :if={@status.parts != []}>
                  <.list_row :for={p <- @status.parts} title={p.name}>
                    <:leading><.object_dot color={p.color} role="part" /></:leading>
                  </.list_row>
                </div>
                <p :if={@status.bom == []} class="px-4 text-footnote text-label-2">
                  No hardware: everything prints.
                </p>
                <div :if={@status.bom != []}>
                  <.list_row
                    :for={line <- @status.bom}
                    title={line["title"]}
                    subtitle={line["buy"]}
                  >
                    <:leading>
                      <span class="guide-count">{line["count"]}×</span>
                    </:leading>
                  </.list_row>
                </div>
                <div :if={@status.tools != []} class="flex flex-wrap gap-2 px-4 pb-3.5">
                  <.chip :for={t <- @status.tools} icon="hero-wrench-screwdriver-mini">{t}</.chip>
                </div>
              </div>
            </.disclosure>
            <%!-- Unchecked or with problems, the notice above already says so and offers it. --%>
            <.list_row
              :if={@status.state == :works}
              id="assembly-check"
              title="Assembly check"
              subtitle={check_line(@status)}
            >
              <:leading>
                <span :if={@checking} class="guide-ring"><.ring size="md" label="Checking" /></span>
                <.status :if={!@checking} tone={check_tone(@status.state)} />
              </:leading>
              <:trailing>
                <.button
                  size="sm"
                  loading={not is_nil(@checking)}
                  data-job-progress={@checking}
                  disabled={not is_nil(@checking) or @chat_only}
                  phx-click="guide_check"
                >
                  {if @status.report, do: "Check again", else: "Check"}
                </.button>
              </:trailing>
            </.list_row>
          </.group>

          <.group :if={@status.guide} id="guide-downloads" header="Downloads">
            <.list_row
              :if={@status.files.pdf}
              id="guide-pdf-download"
              icon="hero-document-arrow-down"
              title="The guide as a PDF"
              href={Clay.Downloads.file_url(@project, @status.files.pdf)}
              download
              chevron
            />
            <.list_row
              :if={@status.files.html}
              id="guide-html-download"
              icon="hero-globe-alt"
              title="The guide as a web page"
              href={Clay.Downloads.file_url(@project, @status.files.html)}
              target="_blank"
              chevron
            />
            <.list_row
              icon="hero-printer"
              title="Print files"
              subtitle="Plates, time and filament"
              disabled={@chat_only}
              phx-click="export_open"
              chevron
            />
            <.list_row
              icon="hero-arrow-path"
              title={make_label(not is_nil(@making), @status)}
              loading={not is_nil(@making)}
              data-job-progress={@making}
              disabled={not is_nil(@making) or @chat_only}
              phx-click="guide_make"
            >
              <:trailing :if={@making}><.ring size="sm" label="Making the guide" /></:trailing>
            </.list_row>
          </.group>

          <div
            :if={@status.guide && @status.files.pictures != []}
            id="guide-picture-downloads"
            class="flex gap-2 overflow-x-auto no-scrollbar -mx-4 px-4"
          >
            <a
              :for={pic <- @status.files.pictures}
              href={Clay.Downloads.file_url(@project, pic)}
              download
              class="w-32 shrink-0"
            >
              <.thumbnail
                src={file_url(@project, pic)}
                alt={"Picture of " <> Path.basename(pic, ".png")}
                aspect="4:3"
                fit="cover"
              />
            </a>
          </div>
        </div>
      </div>

      <%!-- The step player: pinned, so Next stays under the thumb however long the step. --%>
      <nav :if={@current} id="guide-controls" class="guide-player" aria-label="Steps">
        <.button
          id="guide-prev"
          icon="hero-chevron-left-mini"
          disabled={@n <= 1}
          phx-click="guide_step"
          phx-value-n={@n - 1}
        >
          Previous
        </.button>
        <span class="guide-counter">{@n} of {length(@steps)}</span>
        <.icon_button
          id="guide-replay"
          icon="hero-arrow-path"
          label="Replay"
          variant="gray"
          phx-click="guide_replay"
        />
        <.button
          id="guide-next"
          variant="filled"
          trailing_icon="hero-chevron-right-mini"
          disabled={@n >= length(@steps)}
          phx-click="guide_step"
          phx-value-n={@n + 1}
        >
          Next
        </.button>
      </nav>
    </div>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".GuidePanel">
      // A step picked from the list comes up to the top of the guide, where it is described.
      export default {
        mounted() {
          this.el.addEventListener("clay:player", () => {
            const body = this.el.querySelector("#guide-body")
            if (body) body.scrollTo({top: 0, behavior: "smooth"})
          })
        },
      }
    </script>
    """
  end

  # Guide mode ends on the Objects tab, where the assembly is.
  defp leave, do: JS.push("tab", value: %{tab: "objects"})

  defp pick(n),
    do: JS.push("guide_step", value: %{n: n}) |> JS.dispatch("clay:player", to: "#assemble")

  attr :status, :map, required: true
  attr :checking, :any, default: nil
  attr :making, :any, default: nil
  attr :project, Project, required: true
  attr :chat_only, :boolean, default: false

  # One notice, the most important: problems, then not checked, then a stale guide.
  defp guide_notice(%{status: %{state: :problems}} = assigns) do
    ~H"""
    <.notice id="assembly-status" tone="fail" title={problems(@status.issues)}>
      <ul class="mt-1 space-y-1.5">
        <li :for={i <- Enum.take(@status.issues, 6)}>
          <%!-- Tap a problem to see it: the check's picture of the piece moving where it shouldn't. --%>
          <details :if={issue_image(@project, i)}>
            <summary class="cursor-pointer">{i["message"]}</summary>
            <img
              src={issue_image(@project, i)}
              alt={"Picture of: " <> i["message"]}
              loading="lazy"
              class="mt-2 w-full rounded-tile bg-surface"
            />
          </details>
          <span :if={!issue_image(@project, i)}>{i["message"]}</span>
        </li>
      </ul>
      <div class="flex flex-wrap gap-2 mt-3">
        <.button size="sm" variant="filled" icon="hero-sparkles-mini" phx-click="guide_ask">
          Ask {ChatOnly.agent_name()} to fix these
        </.button>
        <.button
          size="sm"
          loading={not is_nil(@checking)}
          data-job-progress={@checking}
          disabled={not is_nil(@checking) or @chat_only}
          phx-click="guide_check"
        >
          Check again
        </.button>
      </div>
    </.notice>
    """
  end

  defp guide_notice(%{status: %{state: :unchecked}} = assigns) do
    ~H"""
    <.notice
      id="assembly-status"
      tone="note"
      icon="hero-clock"
      title={if @status.report, do: "Not checked since the last change", else: "Not checked yet"}
    >
      <:action>
        <.button
          size="sm"
          variant="tinted"
          loading={not is_nil(@checking)}
          data-job-progress={@checking}
          disabled={not is_nil(@checking) or @chat_only}
          phx-click="guide_check"
        >
          Check now
        </.button>
      </:action>
    </.notice>
    """
  end

  defp guide_notice(%{status: %{guide: %{}, stale: true}} = assigns) do
    ~H"""
    <.notice
      id="assembly-status"
      tone="warn"
      icon="hero-arrow-path"
      title="The design changed since this guide was made"
    >
      <:action>
        <.button
          size="sm"
          variant="tinted"
          loading={not is_nil(@making)}
          data-job-progress={@making}
          disabled={not is_nil(@making) or @chat_only}
          phx-click="guide_make"
        >
          Make it again
        </.button>
      </:action>
    </.notice>
    """
  end

  defp guide_notice(assigns), do: ~H""

  defp step_label(%{"kind" => "check"}, _n, _total), do: "Check"
  defp step_label(%{"kind" => "prepare"}, n, total), do: "Step #{n} of #{total} · Prepare"
  defp step_label(_step, n, total), do: "Step #{n} of #{total}"

  defp check_line(%{state: :works} = status) do
    case guide_steps(status) do
      nil -> "It goes together"
      n -> "It goes together in #{n} steps"
    end
  end

  defp check_line(%{state: :problems, issues: issues}), do: problems(issues)
  defp check_line(%{report: nil}), do: "Not checked yet"
  defp check_line(_status), do: "Not checked since the last change"

  defp check_tone(:works), do: "pass"
  defp check_tone(:problems), do: "fail"
  defp check_tone(_), do: "note"

  defp make_label(true, _status), do: "Making the guide"
  defp make_label(_making, %{files: %{pdf: nil}}), do: "Make the guide files"
  defp make_label(_making, %{stale: true}), do: "Make the guide again"
  defp make_label(_making, _status), do: "Make the files again"

  defp issue_image(project, %{"image" => rel}) when is_binary(rel), do: file_url(project, rel)
  defp issue_image(_project, _issue), do: nil

  defp problems(issues) do
    errors = Enum.count(issues, &(&1["severity"] == "error"))
    warnings = length(issues) - errors

    [
      errors > 0 && count(errors, "problem"),
      warnings > 0 && "#{warnings} to look at"
    ]
    |> Enum.filter(& &1)
    |> Enum.join(", ")
    |> case do
      "" -> "It can't be put together yet"
      text -> upcase_first(text)
    end
  end

  defp guide_steps(%{guide: %{"steps" => steps}}), do: length(steps)
  defp guide_steps(%{steps: n}) when n > 0, do: n
  defp guide_steps(_), do: nil

  defp hardware_count(bom),
    do:
      bom
      |> Enum.reject(&(&1["kind"] == "consumable"))
      |> Enum.map(&(&1["count"] || 0))
      |> Enum.sum()

  defp progress(jobs, kind) do
    jobs
    |> Enum.find(&(&1.kind == kind and &1.status == :running))
    |> ClayWeb.Project.Jobs.progress()
  end

  defp count(1, noun), do: "1 #{noun}"
  defp count(n, noun), do: "#{n} #{noun}s"

  defp upcase_first(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest

  defp file_url(project, rel), do: Project.url(project, Path.join(project.dir, rel))
end
