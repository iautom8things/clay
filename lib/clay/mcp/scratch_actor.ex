defmodule Clay.MCP.ScratchActor do
  @moduledoc """
  A trusted caller's own scratch copy of a project, which has no database row
  to look up or authorize (`Clay.Proposals.MixedPick` scores one). Never built
  from a request.
  """
  @enforce_keys [:project]
  defstruct [:project]
end
