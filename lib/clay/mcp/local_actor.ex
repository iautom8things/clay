defmodule Clay.MCP.LocalActor do
  @moduledoc "Project identity carried by an expiring local agent credential."
  @enforce_keys [:tenant_id, :project_id]
  defstruct [:tenant_id, :project_id, :turn_id]

  @doc "Whether the local actor credential is bound to a specific turn ID."
  def turn_bound?(%__MODULE__{turn_id: turn_id}), do: is_binary(turn_id)
  def turn_bound?(_), do: false
end
