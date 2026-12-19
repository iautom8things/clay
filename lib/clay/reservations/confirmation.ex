defmodule Clay.Reservations.Confirmation do
  use Oban.Worker, queue: :default, max_attempts: 10

  import Swoosh.Email
  alias Clay.Reservations.Reservation

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"reservation_id" => id}}) do
    reservation = Clay.Repo.get!(Reservation, id)

    new()
    |> to(reservation.email)
    |> from(Application.fetch_env!(:clay, :reservation_sender))
    |> subject("You're on Clay's founder reservation list")
    |> text_body("""
    You're on the list. Thanks for helping shape Clay.

    Clay: parts that fit your stuff. Holders, bins and inserts for your workshop,
    with designs you can keep editing.

    Founding seats open the day the hosted beta does. We'll email you when they
    open. This is a free interest list, not a purchase or a guaranteed seat.
    You haven't been charged, and there's no account to set up yet.
    """)
    |> Clay.Mailer.deliver()
    |> case do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end
end
