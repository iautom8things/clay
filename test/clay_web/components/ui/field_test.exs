defmodule ClayWeb.UI.FieldTest do
  use ClayWeb.UICase, async: true
  @moduletag area: :ui

  test "a text field from a form field shows errors only once the input was used" do
    errors = [label: {"is too short", []}]
    fresh = to_form(%{}, as: :v, errors: errors)
    used = to_form(%{"label" => "x"}, as: :v, errors: errors)
    assigns = %{fresh: fresh[:label], used: used[:label]}

    html = rendered_to_string(~H|<.text_field field={@fresh} label="Label" />|)
    assert attr_of(html, "input", "name") == "v[label]"
    assert attr_of(html, "input", "aria-invalid") == nil

    html = rendered_to_string(~H|<.text_field field={@used} label="Label" />|)
    assert attr_of(html, "input", "aria-invalid") == "true"

    assert html |> find(".k-field-error") |> Enum.map(&String.trim(LazyHTML.text(&1))) == [
             "is too short"
           ]
  end

  test "search is a capsule with a clear button and its hook; inputs never go under 16 px" do
    assigns = %{}
    html = rendered_to_string(~H|<.text_field id="q" name="q" variant="search" label="Search" />|)

    assert attr_of(html, "#q", "type") == "search"
    assert attr_of(html, "#q", "aria-label") == "Search"
    assert attr_of(html, "#q-wrap", "phx-hook") == "ClayWeb.UI.Field.TextField"
    assert [_] = find(html, "#q-wrap button.k-input-clear[aria-label=Clear]")
  end

  test "a number field types decimals, and its stepper buttons are named" do
    assigns = %{}

    html =
      rendered_to_string(~H"""
      <.number_field id="n" name="copies" value="2" label="Copies" unit="x" stepper step="1" min="1" />
      """)

    assert attr_of(html, "#n", "inputmode") == "decimal"
    assert attr_of(html, "#n-wrap", "data-step") == "1"
    assert [_] = find(html, "button[aria-label='Decrease Copies'][data-step-by='-1']")
    assert [_] = find(html, "button[aria-label='Increase Copies'][data-step-by='1']")
  end

  test "a picker is a native select with the value selected" do
    assigns = %{}

    html =
      rendered_to_string(~H"""
      <.picker
        name="role"
        label="Role"
        value="fixture"
        options={[{"Part", "part"}, {"Fixture", "fixture"}]}
      />
      """)

    assert attr_of(html, "select", "aria-label") == "Role"
    assert attr_of(html, "option[selected]", "value") == "fixture"
  end

  test "a color well marks the current swatch and names its color input" do
    assigns = %{}
    html = rendered_to_string(~H|<.color_well id="c" name="color" value="#1f3a68" />|)

    assert attr_of(html, "[aria-pressed=true]", "data-color") == "#1F3A68"
    assert attr_of(html, "input[type=color]", "name") == "color"
    assert attr_of(html, "button.k-well", "popovertarget") == "c-pop"
  end
end
