defmodule Clay.Plugins.SchemaTest do
  use Clay.TestCase, async: true
  @moduletag area: :geometry

  alias Clay.Plugins.Schema

  describe "the part region rule" do
    @sha String.duplicate("9f", 32)

    defp errors(part), do: Schema.region_errors(%{"include" => [%{"part" => part}]}, "region")

    test "takes a point and, optionally, the face, areas and render it was picked on" do
      assert errors(%{"at" => [12.31, -4.02, 61.7]}) == []

      assert errors(%{
               "at" => [12.31, -4.02, 61.7],
               "face" => 159_823,
               "area_mm2" => 1486.2,
               "part_mm2" => 12_470.5,
               "stl_sha256" => @sha
             }) == []
    end

    test "refuses a missing point, bad areas, a bad face or hash and unknown keys" do
      assert ["region.include[0].part.at must be a point [x, y, z]"] = errors(%{"area_mm2" => 1})
      assert ["region.include[0].part.at must be a point [x, y, z]"] = errors(%{"at" => [1, 2]})

      for bad <- [0, -3.5, "12"] do
        assert ["region.include[0].part.area_mm2 must be a number > 0"] =
                 errors(%{"at" => [0, 0, 0], "area_mm2" => bad})
      end

      assert ["region.include[0].part.part_mm2 must be a number > 0"] =
               errors(%{"at" => [0, 0, 0], "part_mm2" => 0})

      assert ["region.include[0].part.face must be a face number from 0"] =
               errors(%{"at" => [0, 0, 0], "face" => -1})

      for bad <- ["abc", String.upcase(@sha), @sha <> "0"] do
        assert ["region.include[0].part.stl_sha256 must be 64 lowercase hex digits"] =
                 errors(%{"at" => [0, 0, 0], "stl_sha256" => bad})
      end

      assert ["region.include[0].part doesn't take node"] =
               errors(%{"at" => [0, 0, 0], "node" => 4})

      assert [~s(region.include[0].part must be {"at": [x, y, z], ...}, not "head")] =
               errors("head")

      assert ["region.exclude[0] doesn't take mm"] =
               Schema.region_errors(
                 %{"exclude" => [%{"part" => %{"at" => [0, 0, 0]}, "mm" => 2}]},
                 "region"
               )
    end
  end
end
