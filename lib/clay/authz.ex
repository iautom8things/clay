defmodule Clay.Authz do
  @moduledoc "Authorization shared by browser, controller, and MCP entry points."
  import Ecto.Query
  alias Clay.Accounts.{Scope, Tenant, User}
  alias Clay.{Project, Repo}
  alias Clay.Projects.Record

  @project_actions [:open, :read, :write]
  @public_actions [:read, :write]

  def authorize(actor, action, resource)

  def authorize(_actor, action, :public) when action in @public_actions, do: :ok

  def authorize(%Scope{user: %User{} = user, tenant_id: tenant}, action, resource)
      when tenant == user.tenant_id do
    authorize(user, action, resource)
  end

  def authorize(%Clay.MCP.LocalActor{tenant_id: tenant}, :read, {:tenant, tenant}),
    do: known_tenant(tenant)

  def authorize(%Clay.MCP.LocalActor{tenant_id: tenant, project_id: id}, action, %Project{
        id: id,
        tenant_id: tenant
      })
      when action in @project_actions do
    owned_project(tenant, id)
  end

  def authorize(%User{tenant_id: tenant}, action, {:tenant, tenant})
      when action in [:read, :write, :create] and not is_nil(tenant), do: known_tenant(tenant)

  def authorize(%User{tenant_id: tenant}, action, %Project{id: id, tenant_id: tenant})
      when action in @project_actions and not is_nil(tenant) and not is_nil(id) do
    owned_project(tenant, id)
  end

  def authorize(_actor, _action, _resource), do: {:error, :forbidden}

  defp owned_project(tenant, id) do
    if Repo.exists?(from(p in Record, where: p.id == ^id and p.tenant_id == ^tenant)),
      do: :ok,
      else: {:error, :forbidden}
  end

  defp known_tenant(id) do
    if Repo.exists?(from(t in Tenant, where: t.id == ^id)),
      do: :ok,
      else: {:error, :forbidden}
  end
end
