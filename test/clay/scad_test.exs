defmodule Clay.ScadTest do
  use Clay.TestCase, async: true
  @moduletag area: :geometry

  alias Clay.Scad

  @source """
  // Caddy
  /* [Size] */
  // Outer width
  width = 60; // [5:0.5:300]
  wall = 2.4;
  style = "round"; // [round, square]
  lid = true;
  $fn = 32;

  module body() { cube(width); }

  inner = width - 2 * wall;
  """

  test "parses customizer params up to the first module" do
    assert [
             %{
               name: "width",
               value: 60,
               min: 5.0,
               step: 0.5,
               max: 300.0,
               group: "Size",
               description: "Outer width"
             },
             %{name: "wall", value: 2.4, type: :number},
             %{name: "style", value: "round", options: ["round", "square"]},
             %{name: "lid", value: true, type: :bool}
           ] = Scad.params(@source)
  end

  test "stops at the Hidden section" do
    assert [%{name: "a"}] = Scad.params("a = 1;\n/* [Hidden] */\nb = 2;\n")
  end

  test "set_param rewrites only the value and keeps the hint" do
    {:ok, out} = Scad.set_param(@source, "width", 72.5)
    assert out =~ "width = 72.5; // [5:0.5:300]"
    assert out =~ "inner = width - 2 * wall;"

    {:ok, out} = Scad.set_param(@source, "style", "square")
    assert out =~ ~s(style = "square"; // [round, square])
  end

  test "set_param refuses names that are not parameters" do
    assert {:error, "no parameter named inner"} = Scad.set_param(@source, "inner", 3)
  end

  describe "string params stay inside their literal" do
    @label ~s|label = "hi"; // [text]\ncube(1);\n|

    test "a backslash before a quote cannot close the string and add code" do
      attack = ~s|x\\"; cube(9); //|

      {:ok, out} = Scad.set_param(@label, "label", attack)

      assert out == ~s|label = #{Jason.encode!(attack)}; // [text]\ncube(1);\n|
      assert [%{name: "label", value: ^attack}] = Scad.params(out)
    end

    test "a value holding `;` and `//` is replaced whole on the next edit" do
      {:ok, once} = Scad.set_param(@label, "label", ~s|a"; cube(9); //|)
      {:ok, twice} = Scad.set_param(once, "label", "b")

      assert twice == ~s|label = "b"; // [text]\ncube(1);\n|
    end

    test "labels with backslashes and newlines round-trip" do
      for value <- [~S(C:\parts\lid), "two\nlines", "ends with \\"] do
        {:ok, out} = Scad.set_param(@label, "label", value)
        assert [%{value: ^value}] = Scad.params(out)
      end
    end
  end
end
