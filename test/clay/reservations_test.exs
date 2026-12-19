defmodule Clay.ReservationsTest do
  use Clay.DataCase, async: true
  @moduletag area: :runner
  use Oban.Testing, repo: Clay.Repo

  alias Clay.Reservations
  alias Clay.Reservations.{Confirmation, Reservation}

  test "a normalized address is saved once and queues one confirmation" do
    email = "maker-#{System.unique_integer([:positive])}@example.com"
    assert :ok = Reservations.reserve(%{"email" => "  #{String.upcase(email)}  "})
    reservation = Repo.get_by!(Reservation, email: email)
    assert_enqueued(worker: Confirmation, args: %{reservation_id: reservation.id})
    assert :ok = Reservations.reserve(%{"email" => email})
    assert Repo.aggregate(Reservation, :count) == 1
    assert length(all_enqueued(worker: Confirmation)) == 1
  end

  test "invalid and oversized emails save nothing and queue nothing" do
    for email <- [
          "",
          "invalid",
          "a@b",
          "a b@example.com",
          String.duplicate("a", 243) <> "@example.com"
        ] do
      assert {:error, %Ecto.Changeset{valid?: false}} = Reservations.reserve(%{"email" => email})
    end

    assert Repo.aggregate(Reservation, :count) == 0
    refute_enqueued(worker: Confirmation)
  end

  test "a confirmation job delivers the free-list terms to the saved address" do
    email = "maker-#{System.unique_integer([:positive])}@example.com"
    assert :ok = Reservations.reserve(%{"email" => email})
    reservation = Repo.get_by!(Reservation, email: email)
    assert :ok = perform_job(Confirmation, %{reservation_id: reservation.id})
    assert_received {:email, mail}
    assert mail.to == [{"", email}]
    assert mail.subject == "You're on Clay's founder reservation list"
    assert mail.text_body =~ "not a purchase or a guaranteed seat"
    assert mail.text_body =~ "Founding seats open the day the hosted beta does"
  end
end
