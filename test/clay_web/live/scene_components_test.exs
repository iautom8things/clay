defmodule ClayWeb.SceneComponentsTest do
  use Clay.TestCase, async: true
  @moduletag area: :ui

  alias ClayWeb.SceneComponents

  @library [
    %{
      "name" => "french_cleat_rail",
      "title" => "French cleat rail",
      "role" => "context",
      "description" => "Your wall's rail."
    },
    %{
      "name" => "speed_square",
      "title" => "Speed square",
      "role" => "fixture",
      "description" => "A 7 in rafter square."
    },
    %{
      "name" => "t_square_ruler",
      "title" => "T-square ruler",
      "role" => "fixture",
      "description" => "Lying flat."
    }
  ]

  test "the library filter matches every word against the name, title, role and description" do
    names = &Enum.map(SceneComponents.filter_library(@library, &1), fn e -> e["name"] end)

    assert names.("") == ~w(french_cleat_rail speed_square t_square_ruler)
    assert names.("SQUARE") == ~w(speed_square t_square_ruler)
    assert names.("cleat rail") == ~w(french_cleat_rail)
    assert names.("context") == ~w(french_cleat_rail)
    assert names.("rafter square") == ~w(speed_square)
    assert names.("drill") == []
  end
end
