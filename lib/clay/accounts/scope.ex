defmodule Clay.Accounts.Scope do
  @moduledoc "The signed-in user and their personal tenant."

  alias Clay.Accounts.User

  defstruct user: nil, tenant_id: nil

  def for_user(%User{} = user), do: %__MODULE__{user: user, tenant_id: user.tenant_id}
  def for_user(nil), do: nil
end
