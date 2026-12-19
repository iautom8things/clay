defmodule ClayWeb.FoundersLiveTest do
  # shared: application config Turnstile is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui
  use Oban.Testing, repo: Clay.Repo
  import Phoenix.LiveViewTest

  alias Clay.{Repo, Turnstile}
  alias Clay.Reservations.{Confirmation, Reservation}

  setup do
    original = Application.get_env(:clay, Turnstile)

    Application.put_env(:clay, Turnstile,
      site_key: "test-site-key",
      secret_key: "test-secret",
      hostname: "clay.example",
      request_options: [plug: {Req.Test, Turnstile}]
    )

    Req.Test.set_req_test_to_shared()
    on_exit(fn -> Application.put_env(:clay, Turnstile, original) end)
    :ok
  end

  test "visitors can join without an account and receive one queued confirmation", %{conn: conn} do
    Req.Test.stub(Turnstile, fn conn ->
      Req.Test.json(conn, %{
        success: true,
        action: "founder_reservation",
        hostname: "clay.example"
      })
    end)

    email = "visitor-#{System.unique_integer([:positive])}@example.com"
    html = conn |> get(~p"/founders") |> html_response(200)

    assert LazyHTML.from_fragment(html)
           |> LazyHTML.query("#reservation-form")
           |> LazyHTML.to_tree() != []

    {:ok, view, _} = live(conn, ~p"/founders")
    assert has_element?(view, "#founder-title")
    assert has_element?(view, "#founder-trust")
    assert has_element?(view, "#reservation-turnstile[phx-update=ignore]")
    submit(view, email)
    render_async(view, to_timeout(second: 5))
    assert has_element?(view, "#reservation-success[role=status]")
    refute has_element?(view, "#reservation-form")
    reservation = Repo.get_by!(Reservation, email: email)
    assert_enqueued(worker: Confirmation, args: %{reservation_id: reservation.id})

    {:ok, repeat_view, _} = live(conn, ~p"/founders")
    submit(repeat_view, String.upcase(email))
    render_async(repeat_view, to_timeout(second: 5))
    assert has_element?(repeat_view, "#reservation-success")
    assert length(all_enqueued(worker: Confirmation)) == 1
  end

  test "bad email is editable and never creates a reservation", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/founders")
    submit(view, "bad address")
    assert has_element?(view, "#reservation-email[aria-invalid=true]")
    refute has_element?(view, "#reservation-success")
    assert Repo.aggregate(Reservation, :count) == 0
    refute_enqueued(worker: Confirmation)
  end

  test "failed human checks leave the form usable and do not save or email", %{conn: conn} do
    Req.Test.stub(Turnstile, &Req.Test.json(&1, %{success: false}))
    {:ok, view, _} = live(conn, ~p"/founders")
    submit(view, "visitor@example.com")
    render_async(view, to_timeout(second: 5))
    assert has_element?(view, "#reservation-error")
    assert has_element?(view, ~s(#reservation-email[value="visitor@example.com"]))
    assert has_element?(view, "#reservation-form")
    refute has_element?(view, "#reserve-founder[disabled]")
    assert Repo.aggregate(Reservation, :count) == 0
    refute_enqueued(worker: Confirmation)
  end

  test "an unconfigured list tells visitors it is unavailable", %{conn: conn} do
    Application.put_env(:clay, Turnstile, [])
    {:ok, view, _} = live(conn, ~p"/founders")
    assert has_element?(view, "#reservation-unavailable")
    assert has_element?(view, "#reserve-founder[disabled]")
  end

  test "forged submissions to an unavailable list cannot save or queue mail", %{conn: conn} do
    Req.Test.stub(Turnstile, fn _conn -> flunk("unavailable submission reached HTTP") end)

    for settings <- [
          [],
          [secret_key: "1x0000000000000000000000000000000AA", allow_test_keys: true],
          [site_key: "test-site", hostname: "clay.example"]
        ] do
      Application.put_env(
        :clay,
        Turnstile,
        Keyword.put(settings, :request_options, plug: {Req.Test, Turnstile})
      )

      {:ok, view, _} = live(conn, ~p"/founders")
      assert has_element?(view, "#reservation-unavailable")
      assert has_element?(view, "#reserve-founder[disabled]")
      refute has_element?(view, "#reservation-turnstile")

      render_submit(view, "reserve_founder", %{
        "reservation" => %{"email" => "forged@example.com"},
        "cf-turnstile-response" => "XXXX.DUMMY.TOKEN.XXXX"
      })

      render_async(view, to_timeout(second: 5))
      assert has_element?(view, "#reservation-unavailable")
      refute has_element?(view, "#reservation-success")
      assert Repo.aggregate(Reservation, :count) == 0
      refute_enqueued(worker: Confirmation)
    end
  end

  test "a list closed after mount rejects the next submission", %{conn: conn} do
    Req.Test.stub(Turnstile, fn _conn -> flunk("closed submission reached HTTP") end)
    {:ok, view, _} = live(conn, ~p"/founders")
    Application.put_env(:clay, Turnstile, [])
    submit(view, "closed@example.com")
    render_async(view, to_timeout(second: 5))
    assert has_element?(view, "#reservation-unavailable")
    assert has_element?(view, "#reserve-founder[disabled]")
    refute has_element?(view, "#reservation-success")
    assert Repo.aggregate(Reservation, :count) == 0
    refute_enqueued(worker: Confirmation)
  end

  defp submit(view, email) do
    view
    |> form("#reservation-form", reservation: %{email: email})
    |> render_submit(%{"cf-turnstile-response" => "test-token"})
  end
end
