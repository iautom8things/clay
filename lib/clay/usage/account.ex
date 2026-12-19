defmodule Clay.Usage.Account do
  @moduledoc "Trusted plan limits for a personal tenant."
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:tenant_id, :binary_id, autogenerate: false}
  schema "usage_accounts" do
    field :plan, Ecto.Enum, values: [:free, :trial, :credits, :pro]
    field :period_start, :utc_datetime_usec
    field :period_end, :utc_datetime_usec
    field :sandbox_limit_seconds, :integer
    field :storage_limit_bytes, :integer
    field :project_limit, :integer
    field :concurrency_limit, :integer
  end

  def changeset(account, attrs) do
    account
    |> cast(attrs, __schema__(:fields))
    |> validate_required(__schema__(:fields))
    |> validate_period()
    |> foreign_key_constraint(:tenant_id)
    |> check_constraint(:period_end, name: :usage_accounts_check)
  end

  defp validate_period(changeset) do
    case {get_field(changeset, :period_start), get_field(changeset, :period_end)} do
      {%DateTime{} = start, %DateTime{} = finish} ->
        if DateTime.compare(finish, start) == :gt,
          do: changeset,
          else: add_error(changeset, :period_end, "must be after period start")

      _ ->
        changeset
    end
  end
end
