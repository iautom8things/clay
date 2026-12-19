defmodule Clay.Repo.Migrations.IndexChatEventsStagedUploadKey do
  use Ecto.Migration

  # The fit-claim consumer finds a photo's staged-upload record by its key
  # (Clay.FitClaims.Hosted), not by reading the project's whole chat.
  def change do
    create index(:chat_events, [:project_id, "(entry->'staged_upload'->>'key')"],
             where: "(entry->'staged_upload'->>'key') IS NOT NULL",
             name: :chat_events_staged_upload_key
           )
  end
end
