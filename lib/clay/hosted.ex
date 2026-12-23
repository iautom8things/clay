defmodule Clay.Hosted do
  @moduledoc false

  # Clay has no hosted mode. The migration 20261005192000_create_tenant_projects still asks.
  def enabled?, do: false
end
