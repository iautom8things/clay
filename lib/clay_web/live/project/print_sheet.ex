defmodule ClayWeb.Project.PrintSheet do
  @moduledoc false
  use ClayWeb, :html
  alias ClayWeb.PrintComponents
  alias ClayWeb.Project.Live.Printing

  attr :tab, :string, required: true
  attr :plates, :any, required: true
  attr :plate, :integer, required: true
  attr :jobs, :list, required: true
  attr :print_printers, :list, required: true
  attr :print_printer, :any, required: true
  attr :export, :any, required: true
  attr :print_source, :string, required: true
  attr :print_sources, :list, required: true
  attr :print_job, :any, required: true
  attr :print_arm_job, :any, default: nil
  attr :print_package, :any, default: nil
  attr :print_back, :string, required: true
  attr :print_read_only, :boolean, required: true
  attr :plates_undo, :any, required: true
  attr :plates_dismissed, :any, default: nil
  attr :objects, :list, required: true
  attr :current_scope, :any, required: true
  attr :project, :any, required: true
  attr :scene, :any, required: true

  def panel(assigns) do
    export_job = assigns.print_job || (assigns.export && assigns.export["job_id"])

    job =
      if is_nil(assigns.plates) && export_job,
        do: Enum.find(assigns.jobs, &(&1.id == export_job)),
        else: Printing.plates_job(assigns.jobs)

    assigns =
      assigns
      |> assign(:controls_job, job)
      |> assign(
        :layout_error,
        if(
          assigns.print_source == "main" && is_nil(assigns.plates) && job &&
            job.kind == "plates" && job.status == :error,
          do: job.message
        )
      )

    ~H"""
    <PrintComponents.print_tab
      :if={@tab == "print"}
      report={@export}
      back={@print_back}
    >
      <.live_component
        module={ClayWeb.ExportComponents}
        id={if @print_source == "main", do: "export-print", else: "export-print-#{@print_source}"}
        source={@print_source}
        job_id={@print_job}
        arm_job={@print_arm_job}
        package_id={@print_package}
        layout_job={Printing.plates_job(@jobs)}
        layout_error={@layout_error}
        laying_out={
          @print_source == "main" and
            Printing.laying_out?(@jobs)
        }
        current_scope={@current_scope}
        project={@project}
        jobs={@jobs}
        report={@export}
        guide={assemble_tab?(@scene)}
        names={Map.new(@objects, &{&1.id, &1.name})}
        controls={
          %{
            source: @print_source,
            sources: @print_sources,
            layout: @plates,
            plate: @plate,
            job:
              if(@print_source == "main",
                do: @controls_job,
                else: Enum.find(@jobs, &(&1.id == @print_job))
              ),
            printers: @print_printers,
            printer: @print_printer,
            report: @export,
            read_only: @print_read_only,
            undo: @plates_undo != nil,
            dismissed: @plates_dismissed,
            names: Map.new(@objects, &{&1.id, &1.name})
          }
        }
      />
    </PrintComponents.print_tab>
    """
  end

  defp assemble_tab?(%Clay.Scene{} = scene), do: Clay.Guide.applies?(scene)
  defp assemble_tab?(_), do: false
end
