defmodule Clay.FitCalibrationTest do
  # shared: application config fit_coupon_cli is global
  use Clay.DataCase, async: false
  @moduletag area: :geometry

  alias Clay.{Assembly, FitCalibration, Project, Settings, Templates}
  alias Clay.Accounts.Scope
  alias Clay.Assembly.Stl

  import Clay.AccountsFixtures

  setup do
    %{scope: Scope.for_user(user_fixture())}
  end

  describe "record/2" do
    test "saves the coupon readings as the tenant's fit for that printer and material",
         %{scope: scope} do
      refute FitCalibration.calibrated?(scope)

      assert {:ok, fit} =
               FitCalibration.record(scope, %{
                 "printer" => "a1mini",
                 "material" => "petg",
                 "slip" => "0.15",
                 "press" => "0.05"
               })

      assert %{"slip" => 0.15, "press" => 0.05, "source" => "measured"} = fit
      assert Settings.fit(scope, "a1mini", "petg")["slip"] == 0.15
      assert Settings.fit(scope, "x1c", "petg")["source"] == "default"

      assert [%{printer: "a1mini", material: "petg", material_title: "PETG"}] =
               FitCalibration.profiles(scope)

      assert FitCalibration.calibrated?(scope)
      refute FitCalibration.calibrated?(Scope.for_user(user_fixture()))
    end

    test "makes the printer the tenant's default, so renders read its fit", %{scope: scope} do
      assert Settings.default_printer(scope) == "x1c"
      params = %{"printer" => "a1mini", "material" => "petg", "slip" => "0.15"}
      assert {:ok, _} = FitCalibration.record(scope, params)

      assert Settings.default_printer(scope) == "a1mini"
      project = %Project{slug: "zt_fit_default", dir: nil, tenant_id: scope.tenant_id}
      assert Settings.fit(project, nil, "petg")["slip"] == 0.15
    end

    test "says which readings were tried and drops a stale plugin run", %{scope: scope} do
      params = %{"printer" => "x1c", "material" => "pla", "slip" => "0.2", "press" => ""}
      assert {:ok, fit} = FitCalibration.record(scope, params)
      assert FitCalibration.tried(fit) == ["slip"]

      assert {:ok, %{"run" => "r1"}} =
               Settings.put_fit(scope, "x1c", "pla", %{"slip" => 0.3, "run" => "r1"})

      assert {:ok, fit} = FitCalibration.record(scope, params)
      refute Map.has_key?(fit, "run")
      assert FitCalibration.tried(fit) == ["slip"]

      assert {:ok, fit} = FitCalibration.record(scope, %{params | "press" => "0.1"})
      assert FitCalibration.tried(fit) == ["slip", "press"]

      assert {:ok, fit} = FitCalibration.record(scope, params)
      assert %{"press" => 0.1} = fit
      assert FitCalibration.tried(fit) == ["slip", "press"]
    end

    test "keeps the saved press fit when the user didn't try it", %{scope: scope} do
      params = %{"printer" => "x1c", "material" => "pla", "slip" => "0.2", "press" => "0.1"}
      assert {:ok, _} = FitCalibration.record(scope, params)

      assert {:ok, fit} =
               FitCalibration.record(scope, %{params | "slip" => "0.25", "press" => ""})

      assert %{"slip" => 0.25, "press" => 0.1} = fit
    end

    test "refuses readings that aren't on the coupon or contradict each other",
         %{scope: scope} do
      base = %{"printer" => "x1c", "material" => "pla", "slip" => "0.15", "press" => ""}

      for {change, message} <- [
            {%{"slip" => ""}, "Pick the tightest hole the peg slides into"},
            {%{"slip" => "0.12"}, "Pick the tightest hole the peg slides into"},
            {%{"press" => "0.12"}, "Pick a hole label for the press fit"},
            {%{"press" => "0.3"}, "can't be looser than the slide fit"},
            {%{"printer" => "ender3"}, "Pick one of your printers"},
            {%{"printer" => "a1mini", "material" => "abs"}, "Pick the material"}
          ] do
        assert {:error, error} = FitCalibration.record(scope, Map.merge(base, change))
        assert error =~ message
      end

      assert FitCalibration.profiles(scope) == []
    end
  end

  describe "a later holder" do
    @describetag :openscad
    @describetag :tmp_dir

    # A 40 x 20 x 50 mm tape at the default clearance, standing on the cleat
    # holder's pocket floor and lifting out (as in Clay.TemplatesTest).
    setup %{scope: scope, tmp_dir: dir} do
      File.mkdir_p!(Path.join(dir, ".clay"))

      tape = %{
        "id" => "tape",
        "role" => "fixture",
        "source" => %{"type" => "primitive", "shape" => "box", "size" => [40, 20, 50]},
        "transform" => %{"translate" => [0, -50.5, 3]},
        "motion" => %{"path" => [%{"translate" => [0, 0, 100]}]}
      }

      File.write!(
        Path.join(dir, ".clay/scene.json"),
        Jason.encode!(%{"version" => 1, "objects" => [tape]})
      )

      project = %Project{
        slug: "zt_fit_calibration_test",
        dir: dir,
        title: "Wall",
        main: nil,
        tenant_id: scope.tenant_id
      }

      on_exit(fn -> Clay.History.settle() end)
      %{project: project}
    end

    test "cuts its pocket to the tenant's measured slip fit", %{scope: scope, project: p} do
      assert {:ok, _} = Templates.create(p, "cleat_holder", "holder", %{holds: ["tape"]})
      default = volume(p, "holder")

      # The printer slides at 0.10, not the default 0.20: the pocket's 0.40 mm
      # clearance becomes 0.30 on every side and under the tape, so the holder
      # gains about (40.8 x 20.8 - 40.6 x 20.6) x 42.5 + 0.1 x 40.6 x 20.6 mm³.
      assert {:ok, _} =
               FitCalibration.record(scope, %{
                 "printer" => "x1c",
                 "material" => "pla",
                 "slip" => "0.1"
               })

      assert {:ok, _} = Assembly.render(p, views: false)
      assert_in_delta volume(p, "holder") - default, 605, 150

      # A clearance the user chose stays theirs: 0.45, not 0.35, so the holder
      # loses about (40.9 x 20.9 - 40.8 x 20.8) x 42.45 + 0.05 x 40.8 x 20.8 mm³
      # against the default.
      assert {:ok, _} = Clay.Scene.update_object(p, "tape", %{"clearance" => 0.45})
      assert {:ok, _} = Assembly.render(p, views: false)
      assert_in_delta default - volume(p, "holder"), 305, 100
    end

    test "gives clay_clearance the tenant's measured slip fit", %{scope: scope, project: p} do
      File.write!(Path.join(p.dir, "part.scad"), """
      include <.clay/clay.scad>
      c = clay_clearance("tape");
      cube([1, 1, is_undef(c) ? 1 : 100 * c]);
      """)

      frame = %{
        "id" => "frame",
        "role" => "part",
        "source" => %{"type" => "scad", "file" => "part.scad"}
      }

      assert {:ok, _} = Clay.Scene.put_object(p, frame)
      assert {:ok, _} = Assembly.render(p, views: false)
      assert_in_delta height(p, "frame"), 40, 0.05

      params = %{"printer" => "x1c", "material" => "pla", "slip" => "0.1"}
      assert {:ok, _} = FitCalibration.record(scope, params)
      assert {:ok, _} = Assembly.render(p, views: false)
      assert_in_delta height(p, "frame"), 30, 0.05
    end
  end

  defp height(p, id),
    do: Stl.stats(Path.join(p.dir, ".clay/out/objects/#{id}.stl")).bbox.max |> List.last()

  defp volume(p, id), do: Stl.stats(Path.join(p.dir, ".clay/out/objects/#{id}.stl")).volume_mm3

  test "failed coupon readers and impossible labels report unreadable" do
    previous = Application.fetch_env(:clay, :fit_coupon_cli)
    on_exit(fn -> Clay.FakeAgentCLI.restore_env([{:fit_coupon_cli, previous}]) end)

    for result <- [{:error, "reader failed"}, {:ok, %{"slip" => 99, "press" => nil}}] do
      Application.put_env(:clay, :fit_coupon_cli, fn _, _ -> result end)
      assert {:error, :unreadable} = FitCalibration.read_coupon("photo.png", "my coupon")
    end
  end
end
