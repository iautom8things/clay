defmodule Clay.Gateway.Ledger do
  @moduledoc false

  def reserve(session, credits) do
    ceiling = Decimal.new(to_string(session["max_request_credits"]))

    if Decimal.compare(credits, ceiling) == :gt do
      {:error, :reservation_exceeded}
    else
      reservation = %{
        tenant_id: session["tenant_id"],
        session_id: session["session_id"],
        id: Ecto.UUID.generate(),
        credits: credits
      }

      case Clay.Gateway.Repo.query(
             "SELECT public.reserve($1::uuid, $2::uuid, $3::uuid, $4::numeric, 0::bigint, false)",
             Enum.map(
               [reservation.tenant_id, reservation.session_id, reservation.id],
               &Ecto.UUID.dump!/1
             ) ++
               [credits]
           ) do
        {:ok, %{rows: [[%{"state" => "reserved"}]]}} -> {:ok, reservation}
        {:ok, %{rows: [[%{"error" => reason}]]}} -> {:error, {:quota, reason}}
        _ -> {:error, :database_unavailable}
      end
    end
  end
end
