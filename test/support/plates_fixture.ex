defmodule Clay.Test.PlatesFixture do
  @moduledoc """
  A `Clay.Plates` layout as `clay-py plates` returns it, for an X1C, written
  to the project's cache so Print mode opens on it without laying out.
  """

  alias Clay.{Plates, Project}

  @identity [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]

  @doc "Parts `base` (40 mm square), `lid` (20) and `pin` (10): base and lid on plate 1, pin on 2."
  def layout(%Project{} = project, plates \\ nil) do
    %{
      "printer_id" => "x1c",
      "printer" => %{"id" => "x1c", "title" => "Bambu Lab X1C"},
      "bed" => %{
        "size" => [256, 256],
        "height" => 250,
        "margin" => 6,
        "usable" => [6, 6, 250, 250],
        "exclude" => [[0, 0, 18, 28]]
      },
      "spacing" => 8,
      "custom" => false,
      "plates" =>
        plates ||
          [
            plate(1, "Base, Lid", [{"base", [100, 100]}, {"lid", [160, 100]}]),
            plate(2, "Pin", [{"pin", [128, 128]}])
          ],
      "parts" => %{"base" => part("Base", 40), "lid" => part("Lid", 20), "pin" => part("Pin", 10)},
      "issues" => [],
      "input_hash" => Plates.input_hash(project, "x1c")
    }
  end

  @doc "Writes `layout` where `Clay.Plates.cached/2` finds it."
  def cache!(%Project{} = project, layout \\ nil) do
    layout = layout || layout(project)
    path = Project.path(project, "out/plates/#{layout["printer_id"]}.json")
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, Jason.encode!(layout))
    layout
  end

  def plate(n, name, objects) do
    %{
      "n" => n,
      "name" => name,
      "kind" => "packed",
      "fill" => 0.1,
      "moved" => [],
      "objects" =>
        for({id, at} <- objects, do: %{"id" => id, "at" => at, "turn_z" => 0, "custom" => false})
    }
  end

  defp part(name, side) do
    h = side / 2

    %{
      "name" => name,
      "matrix" => @identity,
      "size" => [side, side, 5],
      "pad" => 0,
      "footprint" => [%{"outer" => [[-h, -h], [h, -h], [h, h], [-h, h]], "holes" => []}]
    }
  end
end
