defmodule Clay.Runner.Artifacts do
  @moduledoc "Control-plane artifact verification. Rejected claims retain their replay cursor."

  alias Clay.{Repo, Storage}
  alias Clay.Projects.Record
  alias Clay.Sessions.Session

  def verify(session_id, event, backend \\ Storage.backend())

  def verify(session_id, %{"kind" => "artifact", "payload" => claim} = event, backend) do
    with :ok <- Clay.Runner.Protocol.payload(:event, "artifact", claim),
         %Session{} = session <- Repo.get(Session, session_id),
         %Record{} = project <- Repo.get(Record, session.project_id),
         true <- project.tenant_id == session.tenant_id,
         prefix = "staging/#{session.id}/#{project.id}/",
         true <- String.starts_with?(claim["key"], prefix),
         [lease, object] <- String.split(String.replace_prefix(claim["key"], prefix, ""), "/"),
         {:ok, _} <- Ecto.UUID.cast(lease),
         {:ok, _} <- Ecto.UUID.cast(object),
         {:ok, %{size: size, sha256: sha}} <- Storage.call(backend, :head, [claim["key"]]),
         true <- size == claim["size"] and sha == claim["sha256"] do
      event
    else
      _ -> %{event | "kind" => "artifact_rejected", "payload" => %{}}
    end
  end

  def verify(_session_id, event, _backend), do: event

  @doc "Reads owned artifact bytes and checks the claim again against the downloaded content."
  def fetch(session_id, claim, backend) do
    event = %{"kind" => "artifact", "payload" => claim}

    with ^event <- verify(session_id, event, backend),
         {:ok, data} <- Storage.call(backend, :get, [claim["key"]]),
         true <- byte_size(data) == claim["size"] and Storage.sha256(data) == claim["sha256"] do
      {:ok, data}
    else
      _ -> {:error, :invalid_artifact}
    end
  end
end
