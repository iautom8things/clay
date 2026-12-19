defmodule ClayWeb.FitLiveTest do
  use ClayWeb.ConnCase, async: true
  @moduletag area: :ui

  import Phoenix.LiveViewTest

  alias Clay.Settings

  setup :register_and_log_in_user

  test "saves what fits as the tenant's fit and lists it", %{conn: conn, scope: scope} do
    html = conn |> get(~p"/fit") |> html_response(200)

    assert LazyHTML.from_fragment(html) |> LazyHTML.query("#fit-form") |> LazyHTML.to_tree() !=
             []

    {:ok, view, _html} = live(conn, ~p"/fit")

    assert has_element?(view, "#fit-profiles-empty")
    assert has_element?(view, "#fit-save[disabled]")
    assert has_element?(view, "#slip-010")
    refute has_element?(view, "#slip-none")
    assert has_element?(view, "#press-none")

    view
    |> form("#fit-form", fit: %{printer: "a1mini", material: "petg", slip: "0.15", press: "0.05"})
    |> render_submit()

    assert has_element?(view, "#fit-saved", "Bambu Lab A1 mini now slides at 0.15 mm")
    assert has_element?(view, "#fit-saved", "for this printer from now on")
    assert has_element?(view, "#fit-in-use", "Bambu Lab A1 mini")

    assert has_element?(
             view,
             "#fit-profile-a1mini-petg",
             "Slides at 0.15 mm · presses at 0.05 mm"
           )

    refute has_element?(view, "#fit-profiles-empty")
    assert %{"slip" => 0.15, "press" => 0.05} = Settings.fit(scope, "a1mini", "petg")
  end

  test "an untried press fit reads as not tried", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/fit")

    view
    |> form("#fit-form", fit: %{printer: "x1c", material: "pla", slip: "0.20", press: ""})
    |> render_submit()

    assert has_element?(view, "#fit-profile-x1c-pla", "Slides at 0.20 mm · press not tried")
  end

  test "explains a contradictory reading and saves nothing", %{conn: conn, scope: scope} do
    {:ok, view, _html} = live(conn, ~p"/fit")

    view
    |> form("#fit-form", fit: %{printer: "x1c", material: "pla", slip: "0.10", press: "0.30"})
    |> render_submit()

    assert has_element?(view, "#fit-error", "can't be looser")
    refute has_element?(view, "#fit-saved")
    assert Settings.fit(scope, "x1c", "pla")["source"] == "default"
  end

  test "the material list follows the printer", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/fit")
    assert has_element?(view, "#fit-material option[value=abs]")

    view |> form("#fit-form", fit: %{printer: "a1mini", material: "abs"}) |> render_change()

    refute has_element?(view, "#fit-material option[value=abs]")
    assert has_element?(view, "#fit-material option[value=pla][selected]")
  end

  test "another tenant's fits stay out of the page", %{conn: conn} do
    other = Clay.Accounts.Scope.for_user(Clay.AccountsFixtures.user_fixture())

    {:ok, _} =
      Clay.FitCalibration.record(other, %{
        "printer" => "x1c",
        "material" => "pla",
        "slip" => "0.3"
      })

    {:ok, view, _html} = live(conn, ~p"/fit")
    assert has_element?(view, "#fit-profiles-empty")
    refute has_element?(view, "#fit-profile-x1c-pla")
  end

  test "the projects page invites calibration until a fit is saved", %{conn: conn, scope: scope} do
    {:ok, view, _html} = live(conn, ~p"/")
    assert has_element?(view, "#fit-onboarding-row[href='/fit']")
    assert has_element?(view, "#settings-fit")

    {:ok, _} =
      Clay.FitCalibration.record(scope, %{
        "printer" => "x1c",
        "material" => "pla",
        "slip" => "0.2"
      })

    {:ok, view, _html} = live(conn, ~p"/")
    refute has_element?(view, "#fit-onboarding")
    assert has_element?(view, "#settings-fit")
  end
end
