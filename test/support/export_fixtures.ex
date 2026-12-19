defmodule Clay.ExportFixtures do
  @moduledoc false
  import ExUnit.Assertions

  @doc "Installs disposable presets and a CLI stand-in for package and recovery tests."
  def configure_bambu(dir, printer_ids \\ ["x1c"]) do
    keys = [:bambu_cli, :bambu_profiles_root, :bambu_version]
    previous = Enum.map(keys, &{&1, Application.fetch_env(:clay, &1)})
    ExUnit.Callbacks.on_exit(fn -> Clay.FakeAgentCLI.restore_env(previous) end)
    cli = Path.join(dir, "bambu-studio")

    File.write!(cli, ~S"""
    #!/usr/bin/env python3
    import json, sys, zipfile
    import xml.etree.ElementTree as ET
    from pathlib import Path
    out = Path(sys.argv[sys.argv.index("--outputdir") + 1])
    if "--slice" in sys.argv:
        # Exercise subprocess success without requiring a real slicer.
        with zipfile.ZipFile(sys.argv[-1]) as package:
            plates = ET.fromstring(package.read("Metadata/model_settings.config")).findall("plate")
        for n in range(1, len(plates) + 1):
            (out / f"plate_{n}.gcode").write_text("; fixture slice\n")
    else:
        with zipfile.ZipFile(out / "ref.3mf", "w") as package:
            package.writestr("Metadata/project_settings.config", json.dumps({
                "wall_generator": "classic", "wall_sequence": "outer wall/inner wall",
                "wall_loops": "2", "sparse_infill_pattern": "grid"
            }))
    """)

    File.chmod!(cli, 0o700)
    profiles = Path.join(dir, "profiles")

    for id <- printer_ids,
        printer = Clay.Settings.printer(id),
        [width, depth, height] = printer["bed"],
        {kind, name, values} <- [
          {"machine", printer["machine"],
           %{
             "printable_area" => ["0x0", "#{width}x0", "#{width}x#{depth}", "0x#{depth}"],
             "printable_height" => to_string(height)
           }},
          {"process", printer["process"],
           %{"layer_height" => "0.2", "initial_layer_print_height" => "0.2"}},
          {"filament", printer["filaments"]["pla"], %{"filament_id" => "export-test"}}
        ] do
      folder = Path.join(profiles, kind)
      File.mkdir_p!(folder)
      File.write!(Path.join(folder, name <> ".json"), Jason.encode!(values))
    end

    Application.put_env(:clay, :bambu_cli, cli)
    Application.put_env(:clay, :bambu_profiles_root, profiles)
    Application.put_env(:clay, :bambu_version, "export-test")
  end

  @doc """
  Runs a synchronous export caller while executing its shared print job through
  Oban's manual queue. The job broadcast follows the enqueue transaction, so
  rendering and progress updates run after the durable record commits.
  """
  def run_export(project, fun) when is_function(fun, 0) do
    caller = self()

    executor =
      ExUnit.Callbacks.start_supervised!(
        Supervisor.child_spec(
          {Task,
           fn ->
             receive do
               :run -> :ok
             end

             Clay.Chat.subscribe(Clay.Project.screen_key(project))
             request = Task.async(fun)
             ref = request.ref

             result =
               receive do
                 {:job, %{kind: "export", status: :running}} ->
                   Oban.drain_queue(queue: :exports)
                   Task.await(request, :infinity)

                 {^ref, result} ->
                   Process.demonitor(ref, [:flush])
                   result
               end

             send(caller, {:export_result, self(), result})
           end},
          id: make_ref()
        )
      )

    Ecto.Adapters.SQL.Sandbox.allow(Clay.Repo, caller, executor)
    monitor = Process.monitor(executor)
    send(executor, :run)

    receive do
      {:export_result, ^executor, result} ->
        assert_receive {:DOWN, ^monitor, :process, ^executor, :normal}, to_timeout(second: 15)
        result

      {:DOWN, ^monitor, :process, ^executor, reason} ->
        flunk("the export caller crashed: #{inspect(reason)}")
    after
      to_timeout(minute: 3) -> flunk("the export caller took longer than 3 minutes")
    end
  end
end
