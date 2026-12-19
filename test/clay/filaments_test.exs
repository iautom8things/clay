defmodule Clay.FilamentsTest do
  use Clay.TestCase, async: true
  @moduletag area: :print

  alias Clay.Filaments

  test "the catalog has the lines Clay prints with, keyed by material" do
    assert Enum.map(Filaments.lines(), & &1["material"]) == ~w(pla pla_matte petg abs)
    assert %{"line" => "PLA Basic", "name" => "Beige"} = Filaments.find("pla", "#F7E6DE")
  end

  test "a shared hex keeps its line" do
    assert Filaments.find("pla", "#ffffff")["name"] == "Jade White"
    assert Filaments.find("pla_matte", "#ffffff")["name"] == "Ivory White"
  end

  test "suggestions are the nearest colours as the eye sees them" do
    assert [%{"name" => "Beige", "material" => "pla"} | _] =
             Filaments.nearest("#f5e4dc", material: "pla")

    assert length(Filaments.nearest("#336699", n: 5)) == 5
  end
end
