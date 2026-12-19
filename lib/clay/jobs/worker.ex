defmodule Clay.Jobs.Worker do
  @moduledoc false
  use Oban.Worker, queue: :pipeline, max_attempts: 1

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"id" => id} = args, scheduled_at: scheduled_at}) do
    record = Clay.Repo.get!(Clay.Jobs.Record, id)
    project = Clay.Repo.get(Clay.Projects.Record, record.project_id)

    metadata = %{
      job_id: id,
      project_id: record.project_id,
      tenant_id: project && project.tenant_id,
      session_id: args["session_id"]
    }

    if scheduled_at do
      Clay.Observability.record(
        :queue_age,
        max(DateTime.diff(DateTime.utc_now(), scheduled_at, :millisecond), 0) / 1000,
        metadata
      )
    end

    stage = if record.kind == "export", do: :export, else: :pipeline
    Clay.Observability.stage(stage, metadata, fn -> run(id) end)
  end

  defp run(id) do
    case Clay.Jobs.take_callback(id) do
      nil ->
        Clay.Jobs.interrupt(id)
        {:cancel, "Interrupted. Start the action again."}

      fun ->
        update = &Clay.Jobs.update(id, &1)

        try do
          case fun.(update) do
            {:ok, message} ->
              update.(status: :done, stage: "done", fraction: 1.0, message: message)
              :ok

            {:error, message} ->
              update.(status: :error, stage: "failed", message: to_string(message))
              {:cancel, "Action failed"}
          end
        rescue
          _ ->
            update.(status: :error, stage: "crashed", message: "The action failed. Try again.")
            {:cancel, "Action crashed"}
        catch
          _, _ ->
            Clay.Jobs.interrupt(id)
            {:cancel, "Action interrupted"}
        end
    end
  end
end
