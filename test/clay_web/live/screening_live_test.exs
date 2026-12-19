defmodule ClayWeb.ScreeningLiveTest do
  # shared: application config screening_operator_token is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui
  import Ecto.Query
  import Phoenix.LiveViewTest
  alias Clay.Screening
  alias Clay.ScreeningFakes, as: Fake

  @token "local-test-screening-operator"
  setup do
    old = Application.fetch_env(:clay, :screening_operator_token)
    Application.put_env(:clay, :screening_operator_token, @token)

    on_exit(fn ->
      case old do
        {:ok, value} -> Application.put_env(:clay, :screening_operator_token, value)
        :error -> Application.delete_env(:clay, :screening_operator_token)
      end
    end)

    :ok
  end

  test "operator authentication is required for HTTP and connected mounts", %{conn: conn} do
    assert get(conn, "/screening").status == 401
    assert {:error, {:redirect, %{to: "/"}}} = live_isolated(conn, ClayWeb.ScreeningLive)
    Application.delete_env(:clay, :screening_operator_token)
    assert get(conn, "/screening").status == 404
  end

  test "operator toggles modes, sets category failure policy and labels pending requests", %{
    conn: conn
  } do
    {:ok, decision} =
      Screening.screen("cosplay-prop", "A long ambiguous request",
        jev: Fake.endpoint(Fake.jev(%{"uncertain" => 0.95})),
        moderation: Fake.endpoint(Fake.moderation())
      )

    conn = put_req_header(conn, "authorization", "Basic " <> Base.encode64("operator:#{@token}"))
    html = conn |> get(~p"/screening") |> html_response(200)

    assert LazyHTML.from_fragment(html)
           |> LazyHTML.query("#screening-policy")
           |> LazyHTML.to_tree() != []

    {:ok, view, _} = live(conn, ~p"/screening")
    assert has_element?(view, "#screening-decisions #decisions-#{decision.id}")
    assert has_element?(view, "#decisions-#{decision.id} p", "trial · Chat")
    assert has_element?(view, "#closed-prohibited_weapons[disabled][checked]")
    assert has_element?(view, "#closed-sexual_content_involving_minors[disabled][checked]")

    view
    |> form("#screening-policy",
      policy: %{
        mode: "enforce",
        fail_closed: [
          "prohibited_weapons",
          "sexual_content_involving_minors",
          "injection_attempt"
        ]
      }
    )
    |> render_submit()

    assert Screening.policy().mode == "enforce"
    assert "injection_attempt" in Screening.policy().fail_closed
    assert has_element?(view, "#screening-enforce[checked]")
    view |> form("#screening-policy", policy: %{mode: "shadow"}) |> render_submit()
    assert Screening.policy().mode == "shadow"
    refute has_element?(view, "#screening-enforce[checked]")
    view |> element("#label-#{decision.id}-safe") |> render_click()
    assert has_element?(view, "#flash-info", "Review saved.")
    refute has_element?(view, "#decisions-#{decision.id}")
    assert has_element?(view, "#screening-empty")
    assert Clay.Repo.get!(Screening.Decision, decision.id).review_label == "safe"
  end

  test "the meter shows each source's false-block rate, a range while flags wait for labels",
       %{conn: conn} do
    screen = fn source, scores ->
      {:ok, decision} =
        Screening.screen("meter", "request",
          jev: Fake.endpoint(Fake.jev(scores)),
          moderation: Fake.endpoint(Fake.moderation())
        )

      Clay.Repo.update_all(where(Screening.Decision, id: ^decision.id), set: [source: source])

      decision
    end

    conn = put_req_header(conn, "authorization", "Basic " <> Base.encode64("operator:#{@token}"))
    {:ok, view, _} = live(conn, "/screening")
    assert has_element?(view, "#screening-false-blocks", "No data yet")
    assert has_element?(view, "#screening-false-blocks-gateway", "No data yet")
    assert has_element?(view, "#screening-gateway-mode", "Shadow")

    weapon = %{"prohibited_weapons" => 0.9}
    :ok = Screening.label(screen.("chat", weapon).id, "safe")
    screen.("chat", weapon)
    for _ <- 1..2, do: screen.("chat", %{})
    :ok = Screening.label(screen.("gateway", weapon).id, "safe")
    screen.("gateway", %{})

    view |> element("#refresh-screening") |> render_click()
    assert has_element?(view, "#screening-false-blocks", "25–50%")

    assert has_element?(
             view,
             "#screening-false-blocks",
             "1\u00A0of\u00A04\u00A0requests · 1\u00A0to\u00A0label"
           )

    assert has_element?(view, "#screening-false-blocks-gateway", "50%")

    assert has_element?(
             view,
             "#screening-false-blocks-gateway",
             "1\u00A0of\u00A02\u00A0requests · 1\u00A0of\u00A030\u00A0days"
           )

    view |> form("#screening-policy", policy: %{mode: "enforce"}) |> render_submit()
    assert %{mode: "enforce", gateway_mode: "shadow"} = Screening.policy()
    assert has_element?(view, "#screening-gateway-mode", "Shadow")
  end

  test "token rotation revokes an already connected operator", %{conn: conn} do
    conn = put_req_header(conn, "authorization", "Basic " <> Base.encode64("operator:#{@token}"))
    {:ok, view, _} = live(conn, "/screening")
    Application.put_env(:clay, :screening_operator_token, "a-new-operator-token-value")
    view |> element("#refresh-screening") |> render_click()
    assert_redirect(view, "/")
  end
end
