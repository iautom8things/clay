defmodule Clay.Authz do
  @moduledoc "Authorization shared by browser, controller, and MCP entry points."
  import Ecto.Query
  alias Clay.Accounts.{Scope, Tenant, User}
  alias Clay.{Project, Repo}
  alias Clay.Projects.Record
  alias Clay.Sessions.Session

  @project_actions [:open, :read, :write]
  @public_actions [:read, :write]

  @doc "PubSub topic notified when a tenant's access is revoked (e.g. account deletion)."
  def revocation_topic(tenant_id) when is_binary(tenant_id), do: "authz:revoked:#{tenant_id}"

  def subscribe_revocations(tenant_id) when is_binary(tenant_id) do
    Phoenix.PubSub.subscribe(Clay.PubSub, revocation_topic(tenant_id))
  end

  def broadcast_revoked(tenant_id) when is_binary(tenant_id) do
    Phoenix.PubSub.broadcast(
      Clay.PubSub,
      revocation_topic(tenant_id),
      {:authz_revoked, tenant_id}
    )
  end

  def authorize(actor, action, resource)

  def authorize(_actor, action, :public) when action in @public_actions, do: :ok

  def authorize({:operator, credential}, :write, :screening) do
    if ClayWeb.Plugs.ScreeningOperator.authorized?(credential),
      do: :ok,
      else: {:error, :forbidden}
  end

  def authorize(%Scope{user: %User{} = user, tenant_id: tenant}, action, resource)
      when tenant == user.tenant_id do
    authorize(user, action, resource)
  end

  def authorize(%Session{tenant_id: tenant, state: :active}, :read, {:tenant, tenant}),
    do: active_tenant(tenant)

  def authorize(%Clay.MCP.LocalActor{tenant_id: tenant}, :read, {:tenant, tenant}),
    do: active_tenant(tenant)

  def authorize(%Clay.MCP.LocalActor{tenant_id: tenant, project_id: id}, action, %Project{
        id: id,
        tenant_id: tenant
      })
      when action in @project_actions do
    owned_project(tenant, id)
  end

  def authorize(%User{tenant_id: tenant}, action, {:tenant, tenant})
      when action in [:read, :write, :create] and not is_nil(tenant), do: active_tenant(tenant)

  def authorize(%User{id: id}, :write, :kill_switch) do
    if Repo.exists?(
         from u in User,
           join: t in Tenant,
           on: t.id == u.tenant_id,
           where: u.id == ^id and u.role == :admin and is_nil(t.deletion_requested_at)
       ),
       do: :ok,
       else: {:error, :forbidden}
  end

  def authorize(%User{tenant_id: tenant}, action, %Project{id: id, tenant_id: tenant})
      when action in @project_actions and not is_nil(tenant) and not is_nil(id) do
    owned_project(tenant, id)
  end

  def authorize(%Session{tenant_id: tenant, project_id: id, state: :active}, action, %Project{
        id: id,
        tenant_id: tenant
      })
      when action in @project_actions do
    owned_project(tenant, id)
  end

  def authorize(_actor, _action, _resource), do: {:error, :forbidden}

  defp owned_project(tenant, id) do
    if Repo.exists?(
         from(p in Record,
           join: t in Tenant,
           on: t.id == p.tenant_id,
           where: p.id == ^id and p.tenant_id == ^tenant and is_nil(t.deletion_requested_at)
         )
       ),
       do: :ok,
       else: {:error, :forbidden}
  end

  defp active_tenant(id) do
    if Repo.exists?(from(t in Tenant, where: t.id == ^id and is_nil(t.deletion_requested_at))),
      do: :ok,
      else: {:error, :forbidden}
  end
end
