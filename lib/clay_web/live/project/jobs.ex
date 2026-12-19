defmodule ClayWeb.Project.Jobs do
  @moduledoc """
  Long jobs on the canvas (DESIGN.md 6.1): one glass activity pill per job at
  the top center of the visible canvas, in plain words. Running plugin jobs
  can be cancelled; failed jobs stay until dismissed. A render shows here too,
  and a failed render leaves a warn pill while the canvas shows the last good
  model.
  """
  use ClayWeb, :html

  attr :jobs, :list, required: true, doc: "the jobs to show, oldest first"
  attr :rendering, :boolean, default: false
  attr :render_error, :boolean, default: false

  @doc "The column of pills. Each job keeps its `#job-ID`."
  def activity(assigns) do
    assigns = assign(assigns, jobs: Enum.reverse(assigns.jobs))

    ~H"""
    <div id="activity" class="shell-activity">
      <div :for={job <- @jobs} class="shell-job">
        <.activity_pill
          id={"job-#{job.id}"}
          label={phrase(job)}
          state={if(job.status == :error, do: "failed", else: "working")}
          value={if(job.status == :running, do: job.fraction)}
          meta={percent(job)}
          title={job.status != :error && detail(job)}
        >
          <:action :if={job.kind == "plugin" and job.status == :running}>
            <.button
              id={"cancel-job-#{job.id}"}
              size="sm"
              variant="plain"
              phx-click="plugin_cancel"
            >
              Cancel
            </.button>
          </:action>
          <:action :if={job.status == :error and detail(job)}>
            <.button
              size="sm"
              variant="plain"
              phx-click={show_why(job)}
              aria-controls={"job-#{job.id}-why"}
            >
              Why?
            </.button>
          </:action>
          <:action :if={job.status == :error}>
            <.icon_button
              icon="hero-x-mark-mini"
              label="Dismiss"
              size="sm"
              phx-click="dismiss_job"
              phx-value-id={job.id}
            />
          </:action>
        </.activity_pill>
        <%!-- Why it failed, shown by Why?; a title tooltip never shows on a phone. --%>
        <p
          :if={job.status == :error and detail(job)}
          id={"job-#{job.id}-why"}
          class="shell-why glass-strong"
          hidden
        >
          {detail(job)}
        </p>
      </div>
      <.activity_pill :if={@rendering} id="job-render" label="Rendering" />
      <.activity_pill
        :if={@render_error and not @rendering}
        id="render-error"
        state="warn"
        label="Showing the last good version"
      >
        <:action>
          <.button size="sm" variant="plain" phx-click="tab" phx-value-tab="chat">
            Why?
          </.button>
        </:action>
        <:action>
          <.icon_button
            icon="hero-x-mark-mini"
            label="Dismiss"
            size="sm"
            phx-click="dismiss_render_error"
          />
        </:action>
      </.activity_pill>
    </div>
    """
  end

  @doc """
  A job in a short verb phrase: "Making the print files", "Surface texture".
  A failed job says so.
  """
  def phrase(%{status: :error} = job), do: "#{phrase(%{job | status: :running})} failed"
  def phrase(%{kind: "plugin"} = job), do: plugin_title(job)
  def phrase(%{kind: "export"}), do: "Making the print files"
  def phrase(%{kind: "plates"}), do: "Laying out the plates"
  def phrase(%{kind: "laser"}), do: "Making the laser files"
  def phrase(%{kind: "slicer"}), do: "Opening in Bambu Studio"
  def phrase(%{kind: "rescale"}), do: "Rescaling the reference"
  def phrase(%{kind: "guide"}), do: "Drawing the assembly guide"
  def phrase(%{kind: "assembly check"}), do: "Checking the assembly"
  def phrase(%{kind: "trace"}), do: "Tracing the mat photo"
  def phrase(%{kind: "import object"}), do: "Importing the object"
  def phrase(%{kind: "curve_split"}), do: "Generating curve"
  def phrase(%{kind: "proposal_render"}), do: "Preparing the proposal"
  def phrase(%{kind: "proposal_checks"}), do: "Checking the proposal"
  def phrase(%{kind: "proposal_copy_checks"}), do: "Checking the copied design"
  def phrase(%{kind: "proposal_pick"}), do: "Rendering the picked design"

  def phrase(%{kind: kind}) when kind in ["photogrammetry", "video to 3D", "photo to 3D"],
    do: "Building the 3D reference"

  def phrase(%{kind: "new " <> what}), do: "Making #{what}"
  def phrase(%{kind: kind}), do: upcase_first(kind)

  defp percent(%{status: :running, fraction: f}) when is_number(f), do: "#{round(f * 100)}%"
  defp percent(_job), do: nil

  def progress(%{status: :running} = job),
    do: :erlang.phash2(Map.take(job, [:id, :stage, :fraction]))

  def progress(_), do: nil

  # Client-only, so a helper: the parity scan reads literal phx-click values as events.
  defp show_why(job), do: JS.toggle_attribute({"hidden", ""}, to: "#job-#{job.id}-why")

  def reason(%{kind: kind, message: message} = job, names) when kind in ["export", "plates"],
    do: ClayWeb.ExportComponents.physical_failure(message, names) || detail(job)

  def reason(job, _names), do: detail(job)

  @doc "Plain job progress and recovery guidance for the person's view."
  def detail(%{kind: kind, status: :error, message: message})
      when kind in ["export", "plates"] and is_binary(message) do
    cond do
      String.contains?(message, ["print extras", "print_extras"]) ->
        "Saved print extras could not be added. Open Print to leave them out, download the available STLs or try again."

      String.contains?(message, "no parts") ->
        "There are no parts to print."

      String.starts_with?(message, "Interrupted before completion.") ->
        "Print was interrupted. Start the action again to retry."

      String.contains?(message, "cancelled") ->
        "Print job cancelled. Open Print to try again."

      true ->
        "Could not prepare the print file. Open Print for recovery and retry."
    end
  end

  def detail(%{kind: "export", stage: stage}) when is_binary(stage) do
    if String.contains?(stage, "print extras"),
      do: "Adding print extras",
      else: upcase_first(stage)
  end

  def detail(%{status: :error, message: message}) when is_binary(message) do
    human_error(message)
  end

  def detail(%{kind: "plugin", stage: stage}), do: plugin_stage(stage)
  def detail(%{stage: stage}), do: stage && upcase_first(stage)

  @doc "Returns the raw technical error only when `detail/1` summarized a non-export internal error."
  def technical_detail(%{kind: kind}) when kind in ["export", "plates"], do: nil

  def technical_detail(%{status: :error, message: message} = job) when is_binary(message) do
    shown = detail(job)
    if shown != message, do: message, else: nil
  end

  def technical_detail(_job), do: nil

  defp human_error(message) do
    cond do
      String.contains?(message, ["settings.", "print_extras"]) ->
        "One of the saved print settings isn't supported for this part. Open Print to export without it or adjust print settings."

      String.contains?(message, ["BadBooleanError", "KeyError", "FunctionClauseError", "** ("]) ->
        "This operation hit an internal error. Try running it again."

      true ->
        message
    end
  end

  # A plugin job's stage is "<title>: <stage>".
  defp plugin_title(%{stage: stage} = job) do
    case String.split(to_string(stage), ": ", parts: 2) do
      [title, _] -> title
      _ -> upcase_first(job.kind)
    end
  end

  defp plugin_stage(stage) do
    case String.split(to_string(stage), ": ", parts: 2) do
      [_, rest] -> upcase_first(rest)
      _ -> stage
    end
  end

  defp upcase_first(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest
  defp upcase_first(other), do: other
end
