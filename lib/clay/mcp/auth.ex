defmodule Clay.MCP.Auth do
  @moduledoc "Local MCP bearer credentials and expiring project credentials for agents."

  def token! do
    case Application.get_env(:clay, :mcp_token) do
      token when is_binary(token) and byte_size(token) > 0 -> token
      _ -> raise "Set CLAY_MCP_TOKEN to enable Clay's MCP server and agent clients."
    end
  end

  def headers, do: %{"Authorization" => "Bearer " <> token!()}

  def token!(%Clay.Project{id: id, tenant_id: tenant})
      when is_binary(id) and is_binary(tenant) do
    Phoenix.Token.sign(signing_key(), "local-project-mcp", {tenant, id})
  end

  def token!(_project), do: token!()

  @doc "Signs an expiring local project token bound to a specific turn ID."
  def token_for_turn!(%Clay.Project{id: id, tenant_id: tenant}, turn_id)
      when is_binary(id) and is_binary(tenant) and is_binary(turn_id) do
    Phoenix.Token.sign(signing_key(), "local-project-mcp", {tenant, id, turn_id})
  end

  def token_for_turn!(project, _turn_id), do: token!(project)

  def verify_project(token) do
    with false <- Clay.Hosted.enabled?(),
         {:ok, payload} <-
           Phoenix.Token.verify(signing_key(), "local-project-mcp", token, max_age: 3600) do
      case payload do
        {tenant, project, turn_id} ->
          {:ok, %Clay.MCP.LocalActor{tenant_id: tenant, project_id: project, turn_id: turn_id}}

        {tenant, project} ->
          {:ok, %Clay.MCP.LocalActor{tenant_id: tenant, project_id: project}}

        _ ->
          {:error, :unauthenticated}
      end
    else
      _ -> {:error, :unauthenticated}
    end
  end

  defp signing_key, do: :crypto.hash(:sha256, token!())
end
