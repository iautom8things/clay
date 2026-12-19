defmodule Clay.MCP.WorkerActor do
  @moduledoc """
  The caller of a tool on the hosted worker's loopback (`Clay.MCP.Loopback`):
  the session's own project, as the driver restored it. The worker has no
  Postgres, and admission already checked the session's allowance, so calls
  with this actor skip project lookup and authorization.
  """
  @enforce_keys [:project]
  defstruct [:project]

  @type t :: %__MODULE__{project: Clay.Project.t()}
end
