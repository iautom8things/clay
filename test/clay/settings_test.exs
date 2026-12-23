defmodule Clay.SettingsTest do
  # The settings file is the test run's own (config/test.exs); these tests change it.
  # shared: application config settings_file is global
  use Clay.DataCase, async: false
  @moduletag area: :storage
  import Clay.PluginFixtures, only: [run_plugin: 2]

  alias Clay.Settings

  setup do
    previous = Application.get_env(:clay, :settings_file)

    file =
      Path.join(
        System.tmp_dir!(),
        "clay-settings-test-#{System.unique_integer([:positive])}.json"
      )

    Application.put_env(:clay, :settings_file, file)

    on_exit(fn ->
      Application.put_env(:clay, :settings_file, previous)
      File.rm(file)
    end)

    %{settings: file}
  end

  test "unmeasured, every fit is today's numbers" do
    assert Settings.fit("x1c", "pla") ==
             %{
               "press" => 0.05,
               "slip" => 0.2,
               "free" => 0.4,
               "hole" => 0.0,
               "slop" => 0.15,
               "source" => "default"
             }

    assert Settings.printer()["id"] == "x1c"
    assert Settings.printer("a1mini")["usable"] == [168, 168, 180]
    refute Map.has_key?(Settings.printer("a1mini")["filaments"], "abs")
    assert Settings.printer("a1mini")["filaments"]["pla_matte"] == "Bambu PLA Matte @BBL A1M"
    assert Settings.printer("x1c")["filaments"]["pla_matte"] == "Bambu PLA Matte @BBL X1C"
  end

  test "a measured fit round-trips through the file, per printer and material", %{settings: file} do
    assert {:ok, fit} =
             Settings.put_fit("a1mini", "petg", %{
               "slip" => 0.15,
               "hole" => 0.05,
               "note" => "0.15 slides"
             })

    assert %{
             "slip" => 0.15,
             "hole" => 0.05,
             "press" => 0.05,
             "source" => "measured",
             "note" => "0.15 slides"
           } = fit

    assert Settings.fit("a1mini", "petg") == fit
    assert Settings.fit("a1mini", "pla")["source"] == "default"
    assert Settings.fit("x1c", "petg")["source"] == "default"

    assert %{"version" => 1, "fits" => %{"a1mini/petg" => %{"measured_at" => _}}} =
             Jason.decode!(File.read!(file))
  end

  test "values out of range are refused, all at once" do
    assert {:error, msg} =
             Settings.put_fit("x1c", "pla", %{"slip" => 1.5, "hole" => -0.5, "snug" => 0.1})

    assert msg =~ "slip must be a number of mm between 0 and 1"
    assert msg =~ "hole must be a number of mm between -0.3 and 0.5"
    assert msg =~ "snug isn't a fit value"
    assert {:error, "no printer \"p1s\"" <> _} = Settings.put_fit("p1s", "pla", %{"slip" => 0.1})
  end

  @tag :openscad
  test "an analyze run's fit lands in the settings" do
    dir = Path.join(System.tmp_dir!(), "clay-settings-run-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, ".clay"))
    File.write!(Path.join(dir, "part.scad"), "cube(10);\n")

    project = %Clay.Project{
      slug: "zt_settings_#{System.unique_integer([:positive])}",
      dir: dir,
      title: "P",
      main: "part.scad"
    }

    on_exit(fn ->
      Clay.History.settle()
      File.rm_rf(dir)
    end)

    assert {:ok, run} =
             run_plugin(project, %{
               "plugin" => "measure",
               "inputs" => %{"object" => "main"},
               "params" => %{"record" => true, "printer" => "a1mini"}
             })

    assert run["fit_saved"] =~
             "Saved the PLA fit for the A1 mini: slip 0.15, press 0.05, free 0.4, hole 0.0, $slop 0.15."

    assert run["data"]["printer"] == "a1mini"
    assert Settings.fit("a1mini", "pla")["slip"] == 0.15
  end
end
