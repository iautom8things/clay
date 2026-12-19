defmodule Clay.Sessions.Session do
  @moduledoc "Durable identity and lease for one sandbox task."

  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @fields ~w(id tenant_id project_id reservation_id task_arn attempt_token source_ip image_digest tool_profile lease_expires_at payer model max_request_credits sealed_credential)a

  schema "sessions" do
    field :tenant_id, Ecto.UUID
    field :project_id, Ecto.UUID
    field :reservation_id, Ecto.UUID
    field :task_arn, :string
    field :attempt_token, Ecto.UUID, autogenerate: true
    field :source_ip, :string
    field :image_digest, :string
    field :tool_profile, :string
    field :lease_expires_at, :utc_datetime

    field :payer, Ecto.Enum,
      values: [:clay, :byo_api_key, :openrouter, :chatgpt_plan],
      default: :clay

    field :model, :string, default: "gpt-6.1-sol"
    field :max_request_credits, :decimal, default: Decimal.new(25)
    field :sealed_credential, :binary, redact: true

    field :state, Ecto.Enum,
      values: [:active, :inactive, :stopped, :quarantined],
      default: :active

    timestamps(type: :utc_datetime)
  end

  def changeset(session, attrs) do
    session
    |> cast(attrs, @fields)
    |> validate_required(@fields -- [:attempt_token, :source_ip, :id, :sealed_credential])
    |> check_constraint(:sealed_credential, name: :sessions_sealed_credential)
    |> validate_format(:image_digest, ~r/\Asha256:[0-9a-f]{64}\z/)
    |> validate_length(:task_arn, max: 2048)
    |> validate_length(:tool_profile, max: 255)
    |> validate_inclusion(:model, ["gpt-6.1-sol"])
    |> validate_number(:max_request_credits, greater_than: 0, less_than_or_equal_to: 25)
    |> normalize_source_ip()
    |> unique_constraint(:attempt_token)
    |> unique_constraint(:task_arn)
  end

  def state_changeset(session, state) do
    session
    |> cast(%{state: state}, [:state])
    |> validate_required([:state])
    |> check_constraint(:state, name: :sessions_state_check)
  end

  def normalize_ip(ip) when is_binary(ip) do
    case :inet.parse_address(:binary.bin_to_list(ip)) do
      {:ok, address} -> {:ok, address |> :inet.ntoa() |> List.to_string()}
      {:error, _} -> :error
    end
  end

  def normalize_ip(ip) when is_tuple(ip) do
    case :inet.ntoa(ip) do
      {:error, _} -> :error
      address -> {:ok, List.to_string(address)}
    end
  end

  def normalize_ip(_), do: :error

  defp normalize_source_ip(changeset) do
    case fetch_change(changeset, :source_ip) do
      {:ok, nil} ->
        changeset

      {:ok, ip} ->
        case normalize_ip(ip) do
          {:ok, ip} -> put_change(changeset, :source_ip, ip)
          :error -> add_error(changeset, :source_ip, "must be an IP address")
        end

      :error ->
        changeset
    end
  end
end
