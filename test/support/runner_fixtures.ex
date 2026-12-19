defmodule Clay.RunnerFixtures do
  def session_fixture(attrs \\ %{}) do
    defaults = %{
      tenant_id: Ecto.UUID.generate(),
      project_id: Ecto.UUID.generate(),
      reservation_id: Ecto.UUID.generate(),
      task_arn: "local-task-" <> Ecto.UUID.generate(),
      source_ip: "127.0.0.1",
      image_digest: "sha256:" <> String.duplicate("a", 64),
      tool_profile: "design",
      lease_expires_at: DateTime.utc_now() |> DateTime.add(3600) |> DateTime.truncate(:second)
    }

    {:ok, session} = Clay.Sessions.create(Map.merge(defaults, attrs))
    session
  end
end
