defmodule Clay.UploadsTest do
  use Clay.TestCase, async: true
  @moduletag area: :storage

  alias Clay.Uploads

  @tag spec: "clay.uploads.local_unrestricted"
  test "uploads have only a runaway ceiling, and .scad has a MIME type" do
    assert Uploads.max_entries() == 10_000
    assert Uploads.max_file_size() == 100_000_000_000
    assert MIME.from_path("bracket.scad") == "text/x-openscad"
  end
end
