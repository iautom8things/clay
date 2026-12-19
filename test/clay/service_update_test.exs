defmodule Clay.ServiceUpdateTest do
  use Clay.TestCase, async: true
  @moduletag area: :runner
  @moduletag :integration
  @moduletag :tmp_dir
  @moduletag spec: "clay.local_service.update"

  setup_all do
    tmp = Path.join(System.tmp_dir!(), "clay-update-template-#{Ecto.UUID.generate()}")
    File.mkdir_p!(tmp)
    git_fixture(tmp)
    on_exit(fn -> File.rm_rf!(tmp) end)
    %{update_template: tmp}
  end

  setup %{update_template: template} do
    Process.put(:update_template, template)
    :ok
  end

  test "staging precedes downtime and a successful build starts clean main", %{tmp_dir: tmp} do
    assert File.read!("bin/clay") =~ "${CLAY_READY_ATTEMPTS:-36}"
    result = update(tmp)
    assert result.exit == 0, result.output
    assert result.head == result.target
    assert result.branch == "main"
    assert result.dirty == ""
    assert result.loaded == "new"
    assert Enum.all?(result.artifacts, &(&1 == "new"))
    before?(result.events, "deps:new", "bootout:old")
    before?(result.events, "npm:assets:new", "bootout:old")
    before?(result.events, "npm:priv/agent/claude_sdk:new", "bootout:old")
    before?(result.events, "bootout:old", "pull")
    before?(result.events, "migrate:new", "bootstrap:new")
    assert List.last(result.events) == "health:new"
    refute File.exists?(Path.join(tmp, "primary/.git/clay-update.lock"))
  end

  for step <- ~w(fetch deps assets-npm sdk-npm backup) do
    test "#{step} failure keeps the original service running before downtime", %{tmp_dir: tmp} do
      step = unquote(step)
      result = update(tmp, step)
      restored?(result, step)
      refute "bootout:old" in result.events
      refute "bootstrap:new" in result.events
      refute "bootstrap:old" in result.events
    end
  end

  for step <-
        ~w(pull dependency-install compile assets-setup assets-build migrate bootstrap readiness) do
    test "#{step} failure restores the previous commit and build before verified bootstrap", %{
      tmp_dir: tmp
    } do
      step = unquote(step)
      result = update(tmp, step)
      restored?(result, step)
      before?(result.events, "compile-ok:old", "bootstrap:old")

      if step in ~w(pull dependency-install compile assets-setup assets-build migrate) do
        refute "bootstrap:new" in result.events
      end
    end
  end

  test "update exports the installed service's environment and succeeds", %{tmp_dir: tmp} do
    source = File.read!("bin/clay")
    [function] = Regex.run(~r/export_service_env\(\) \{.*?\n\}/s, source)
    plist = Path.join(tmp, "service.plist")
    printed = Path.join(tmp, "printed")
    File.write!(plist, "")

    File.write!(printed, """
    Dict {
        CLAY_SERVICE = true
        CODEX_HOME = /tmp/my codex & <team>
        PORT = 4747
    }
    """)

    script = """
    PLIST=#{inspect(plist)}
    plist_buddy() { cat #{inspect(printed)}; }
    #{String.replace(function, "/usr/libexec/PlistBuddy", "plist_buddy")}
    export_service_env || exit 7
    print -r -- "$CLAY_SERVICE|$PORT|$CODEX_HOME"
    """

    assert {"true|4747|/tmp/my codex & <team>\n", 0} =
             System.cmd("/bin/zsh", ["-fc", script], stderr_to_stdout: true)
  end

  test "pull waits for the unloaded PID to exit", %{tmp_dir: tmp} do
    result = update(tmp, "none", "none", 2)
    assert result.exit == 0, result.output
    before?(result.events, "process-exited", "pull")
  end

  test "a stop timeout still restores the unloaded job without changing main", %{tmp_dir: tmp} do
    result = update(tmp, "none", "none", 31)
    assert result.exit == 75, result.output
    assert result.head == result.previous
    assert result.loaded == "old"
    assert List.last(result.events) == "health:old"
    refute "pull" in result.events
  end

  for failure <- ~w(compile bootstrap) do
    test "restoration retries a failed old #{failure} before it can finish", %{tmp_dir: tmp} do
      result = update(tmp, "compile", unquote(failure))
      restored?(result, "compile")
      assert Enum.count(result.events, &(&1 == "#{unquote(failure)}:old")) == 2

      if unquote(failure) == "compile",
        do: assert(Enum.count(result.events, &(&1 == "bootstrap:old")) == 1)

      before?(result.events, "recovery-failure:#{unquote(failure)}", "health:old")
    end
  end

  test "rollback keeps the restored job loaded while readiness is unavailable", %{tmp_dir: tmp} do
    result = update(tmp, "compile", "readiness")
    restored?(result, "compile")
    assert Enum.count(result.events, &(&1 == "bootstrap:old")) == 1
    assert Enum.count(result.events, &(&1 == "compile:old")) == 1
    assert result.output =~ "Restored service is loaded; waiting for readiness"
  end

  test "persistent restore compile failure stops after three attempts with manual commands", %{
    tmp_dir: tmp
  } do
    result = update(tmp, "compile", "compile-persistent")
    assert result.exit == 42, result.output
    assert Enum.count(result.events, &(&1 == "compile:old")) == 3
    assert result.loaded == nil
    refute "bootstrap:old" in result.events
    refute "bootstrap:new" in result.events
    assert result.output =~ "Automatic recovery failed after 3 attempts"
    manual_recovery?(result, tmp)
  end

  for {signal, exit_code} <- [{"INT", 130}, {"TERM", 143}, {"HUP", 129}] do
    test "#{signal} during restore compile exits after that step with the backup intact", %{
      tmp_dir: tmp
    } do
      result = update(tmp, "compile", "signal-#{unquote(signal)}")
      assert result.exit == unquote(exit_code), result.output
      assert Enum.count(result.events, &(&1 == "compile:old")) == 1
      assert List.last(result.events) == "compile-step-finished"
      assert result.loaded == nil
      refute "bootstrap:old" in result.events
      assert result.output =~ "Recovery interrupted after the current step"
      manual_recovery?(result, tmp)
    end
  end

  test "persistent restore readiness failure stops without unloading the restored job", %{
    tmp_dir: tmp
  } do
    result = update(tmp, "compile", "readiness-persistent")
    assert result.exit == 42, result.output
    assert result.loaded == "old"
    assert Enum.count(result.events, &(&1 == "bootstrap:old")) == 1
    assert Enum.count(result.events, &(&1 == "compile:old")) == 1
    assert Enum.count(result.events, &(&1 == "readiness-failed:old")) == 6
    assert result.output =~ "Automatic recovery failed after 3 attempts"
    manual_recovery?(result, tmp)
  end

  describe "waiting for people" do
    @describetag spec: "clay.local_service.update_waits"

    @busy "Someone used Clay in a browser 1 min ago.\nA proposal round is running.\n\n200"

    test "update waits while someone uses Clay, says why once, then goes ahead", %{tmp_dir: tmp} do
      result = wait(tmp, "people", answers: [@busy, @busy])
      assert result.exit == 0, result.output

      assert result.output == """
             Waiting to restart Clay Local:
               Someone used Clay in a browser 1 min ago.
               A proposal round is running.
             Run bin/clay update --now to skip waiting for people. It still waits for agent turns.
             idle
             """

      assert result.sleeps == 2
    end

    test "--now still waits for a running turn but not for people", %{tmp_dir: tmp} do
      result = wait(tmp, "", turns: 1, answers: [@busy])
      assert result.exit == 0, result.output

      assert result.output ==
               "Waiting to restart Clay Local:\n  An agent turn is running.\nidle\n"

      assert result.curls == 0
      assert result.sleeps == 1
    end

    test "an unanswered check waits, and a Clay without the check does not", %{tmp_dir: tmp} do
      result = wait(tmp, "people", answers: [:timeout, "\n404"])
      assert result.exit == 0, result.output
      assert result.output =~ "  Clay Local didn't answer the activity check.\n"
      assert result.sleeps == 1
    end

    test "update gives up after 30 minutes of people using Clay", %{tmp_dir: tmp} do
      result = wait(tmp, "people", later: @busy)
      assert result.exit == 75
      assert result.output =~ "Clay Local is still busy after 30 minutes; not restarting."
      refute result.output =~ "idle"
      assert result.sleeps == 180
    end
  end

  test "skips deps, npm ci and assets.deploy when lockfiles and assets are unchanged, and --now skips waiting for people",
       %{tmp_dir: tmp} do
    result = update(tmp, "none", "none", 0, unchanged_lockfiles: true, now: true)
    assert result.exit == 0, result.output
    assert result.head == result.target
    assert "idle:" in result.events
    refute "idle:people" in result.events
    refute "deps:new" in result.events
    refute "npm:assets:new" in result.events
    refute "npm:priv/agent/claude_sdk:new" in result.events
    refute "assets-setup:new" in result.events
    refute "assets-build:new" in result.events
    assert "compile:new" in result.events
    assert "migrate:new" in result.events
    assert List.last(result.events) == "health:new"
  end

  test "update --help prints usage and exits 2" do
    {output, status} =
      System.cmd("/bin/zsh", ["bin/clay", "update", "--help"], stderr_to_stdout: true)

    assert status == 2
    assert output =~ "usage: bin/clay"
  end

  # Runs bin/clay's own wait with its turn check, curl and sleep stubbed.
  defp wait(tmp, people, opts) do
    for {answer, n} <- Enum.with_index(Keyword.get(opts, :answers, []), 1) do
      if answer == :timeout do
        File.write!(Path.join(tmp, "answer-#{n}"), "\n000")
        File.write!(Path.join(tmp, "timeout-#{n}"), "")
      else
        File.write!(Path.join(tmp, "answer-#{n}"), answer)
      end
    end

    File.write!(Path.join(tmp, "later"), Keyword.get(opts, :later, "\n200"))
    File.write!(Path.join(tmp, "turns"), to_string(Keyword.get(opts, :turns, 0)))

    [_, functions] =
      Regex.run(~r/\n(clay_in_use\(\) \{.*?)\nstop_service\(\) \{/s, File.read!("bin/clay"))

    script = """
    set -euo pipefail
    PORT=4758
    state="$1"
    count() {
      local n=$(( $(cat "$state/$1" 2>/dev/null || print 0) + 1 ))
      print -r -- $n > "$state/$1"
      print -r -- $n
    }
    turn_running() {
      local left=$(cat "$state/turns")
      (( left > 0 )) || return 1
      print -r -- $((left - 1)) > "$state/turns"
    }
    curl() {
      local n=$(count curls)
      [[ "$*" == *localhost:4758/health/activity* ]] || return 97
      if [[ -e "$state/answer-$n" ]]; then cat "$state/answer-$n"; else cat "$state/later"; fi
      [[ ! -e "$state/timeout-$n" ]] || return 28
    }
    sleep() { count sleeps > /dev/null; }
    #{functions}
    wait_for_idle "$2"
    echo idle
    """

    {output, exit_code} =
      System.cmd("/bin/zsh", ["-c", script, "wait-test", tmp, people], stderr_to_stdout: true)

    counted = fn name ->
      case File.read(Path.join(tmp, name)) do
        {:ok, n} -> n |> String.trim() |> String.to_integer()
        {:error, :enoent} -> 0
      end
    end

    %{output: output, exit: exit_code, sleeps: counted.("sleeps"), curls: counted.("curls")}
  end

  defp manual_recovery?(result, tmp) do
    assert result.head == result.previous
    assert result.branch == "main"
    assert result.dirty == ""
    assert Enum.all?(result.artifacts, &(&1 == "old"))
    [backup] = result.backups
    assert result.output =~ "Backup: #{backup}"
    assert result.output =~ "Previous commit: #{result.previous}"
    assert result.output =~ "git reset --hard #{result.previous}"
    assert result.output =~ "MIX_ENV=dev CLAY_SERVICE=true mix compile"
    assert result.output =~ "launchctl bootstrap"
    assert result.output =~ "curl --fail --max-time 5 http://localhost:4758/"
    refute result.output =~ "Restored #{result.previous} on main and verified"
    refute result.output =~ "recovery did not converge"
    refute File.exists?(Path.join(tmp, "primary/.git/clay-update.lock"))
    assert File.read!(Path.join(backup, "_build/service/dev/runtime")) == "old"

    [_, commands] =
      Regex.run(~r{/bin/zsh -e <<'CLAY_RESTORE'\n(.*?)\nCLAY_RESTORE}s, result.output)

    command_file = Path.join(tmp, "manual-restore.zsh")
    File.write!(command_file, commands)
    assert {_, 0} = System.cmd("/bin/zsh", ["-n", command_file], stderr_to_stdout: true)
  end

  defp restored?(result, step) do
    assert result.exit != 0
    assert result.output =~ "failed at #{step}"
    assert result.head == result.previous
    assert result.branch == "main"
    assert result.dirty == ""
    assert result.loaded == "old"
    assert Enum.all?(result.artifacts, &(&1 == "old"))
    assert List.last(result.events) == "health:old"
  end

  defp before?(events, first, second) do
    left = Enum.find_index(events, &(&1 == first))
    reverse_right = Enum.find_index(Enum.reverse(events), &(&1 == second))
    right = if reverse_right, do: length(events) - reverse_right - 1
    assert is_integer(left), "missing #{first}: #{inspect(events)}"
    assert is_integer(right), "missing #{second}: #{inspect(events)}"
    assert left < right, inspect(events)
  end

  defp git_fixture(tmp) do
    remote = Path.join(tmp, "remote")
    primary = Path.join(tmp, "primary")
    File.mkdir_p!(remote)
    git!(remote, ["init", "-q", "-b", "main"])
    git!(remote, ["config", "user.name", "Update fixture"])
    git!(remote, ["config", "user.email", "fixture@example.invalid"])
    git!(remote, ["config", "commit.gpgsign", "false"])
    git!(remote, ["config", "core.hooksPath", "/dev/null"])
    File.write!(Path.join(remote, ".gitignore"), "_build/\ndeps/\nassets/node_modules/\npriv/\n")
    File.write!(Path.join(remote, "version"), "old")
    git!(remote, ["add", "."])
    git!(remote, ["commit", "-qm", "Old working version"])
    previous = git!(remote, ["rev-parse", "HEAD"])
    git!(tmp, ["clone", "-q", remote, primary])
    git!(primary, ["config", "core.hooksPath", "/dev/null"])
    File.write!(Path.join(remote, "version"), "new")
    git!(remote, ["commit", "-qam", "Candidate version"])
    target = git!(remote, ["rev-parse", "HEAD"])
    %{previous: previous, target: target}
  end

  defp update(tmp, failure \\ "none", recovery_failure \\ "none", stop_delay \\ 0, opts \\ []) do
    remote = Path.join(tmp, "remote")
    primary = Path.join(tmp, "primary")

    if Keyword.get(opts, :unchanged_lockfiles, false) do
      File.mkdir_p!(remote)
      git!(remote, ["init", "-q", "-b", "main"])
      git!(remote, ["config", "user.name", "Update fixture"])
      git!(remote, ["config", "user.email", "fixture@example.invalid"])
      git!(remote, ["config", "commit.gpgsign", "false"])
      git!(remote, ["config", "core.hooksPath", "/dev/null"])

      File.write!(
        Path.join(remote, ".gitignore"),
        "_build/\ndeps/\nassets/node_modules/\npriv/static/\npriv/native/\npriv/agent/claude_sdk/node_modules/\n"
      )

      File.write!(Path.join(remote, "mix.exs"), "mix")
      File.write!(Path.join(remote, "mix.lock"), "lock")
      File.mkdir_p!(Path.join(remote, "assets"))
      File.write!(Path.join(remote, "assets/package-lock.json"), "{}")
      File.mkdir_p!(Path.join(remote, "priv/agent/claude_sdk"))
      File.write!(Path.join(remote, "priv/agent/claude_sdk/package-lock.json"), "{}")
      File.write!(Path.join(remote, "version"), "old")
      git!(remote, ["add", "."])
      git!(remote, ["commit", "-qm", "Old working version"])
      git!(tmp, ["clone", "-q", remote, primary])
      git!(primary, ["config", "core.hooksPath", "/dev/null"])
      File.write!(Path.join(remote, "version"), "new")
      git!(remote, ["commit", "-qam", "Candidate version without lockfile or asset changes"])
    else
      File.cp_r!(Path.join(Process.get(:update_template), "remote"), remote)
      File.cp_r!(Path.join(Process.get(:update_template), "primary"), primary)
      git!(primary, ["remote", "set-url", "origin", remote])
    end

    previous = git!(primary, ["rev-parse", "HEAD"])
    target = git!(remote, ["rev-parse", "HEAD"])
    unchanged_lockfiles? = Keyword.get(opts, :unchanged_lockfiles, false)
    now? = Keyword.get(opts, :now, false)

    artifacts =
      ~w(_build/service/dev deps assets/node_modules priv/agent/claude_sdk/node_modules priv/static priv/native)

    for directory <- artifacts do
      File.mkdir_p!(Path.join(primary, directory))
      name = if directory == "priv/native", do: "download-reader", else: "runtime"
      File.write!(Path.join([primary, directory, name]), "old")
    end

    File.write!(Path.join(tmp, "loaded"), "old")
    File.write!(Path.join(tmp, "stop-delay"), to_string(stop_delay))
    File.write!(Path.join(tmp, "clay.log"), "")
    source = File.read!("bin/clay")
    [_, helpers] = Regex.run(~r/(stop_service\(\) \{.*?)\nusage\(\) \{/s, source)
    [_, body] = Regex.run(~r/\n  update\)\n(.*?)\n    ;;/s, source)

    script = """
    set -euo pipefail
    CLAY_READY_ATTEMPTS=2
    CLAY_UPDATE_NOW=#{if now?, do: "true", else: "false"}
    unchanged_lockfiles=#{if unchanged_lockfiles?, do: "true", else: "false"}
    test_root="$1"
    service_dir="$1/primary"
    TMPDIR="$1"
    LOG="$1/clay.log"
    PLIST="$1/service.plist"
    LABEL=test
    PORT=4758
    failure="$2"
    recovery_failure="$3"
    record() { print -r -- "$*" >> "$test_root/events"; }
    fail_once() {
      if [[ "$failure" == "$1" && ! -e "$test_root/failed" ]]; then
        touch "$test_root/failed"
        record "failure:$1"
        return 42
      fi
    }
    service_root() { print -r -- "$service_dir"; }
    wait_for_idle() { record "idle:${1:-}"; }
    export_service_env() { record environment; }
    git() {
      if [[ "$*" == *' fetch '* ]]; then record fetch; fail_once fetch || return; fi
      if [[ "$*" == *' pull '* ]]; then record pull; fail_once pull || return; fi
      if [[ "$*" == *' reset '* ]]; then record reset; fi
      command git "$@"
    }
    launchctl() {
      case "$1" in
        print)
          [[ -e "$test_root/loaded" ]] || return 1
          print 'pid = 123'
          ;;
        bootout)
          record "bootout:$(cat "$test_root/loaded")"
          rm "$test_root/loaded"
          touch "$test_root/stopping"
          ;;
        bootstrap)
          local version=$(cat "$service_dir/version")
          record "bootstrap:$version"
          if [[ "$version" == new ]]; then fail_once bootstrap || return; fi
          if [[ "$version" == old && "$recovery_failure" == bootstrap && ! -e "$test_root/recovery-failed" ]]; then
            touch "$test_root/recovery-failed"; record recovery-failure:bootstrap; return 43
          fi
          if [[ "$unchanged_lockfiles" == true ]]; then
            for entry in _build/service/dev/runtime priv/native/download-reader; do
              [[ $(cat "$service_dir/$entry") == "$version" ]] || return 91
            done
          else
            for entry in _build/service/dev/runtime deps/runtime assets/node_modules/runtime priv/agent/claude_sdk/node_modules/runtime priv/static/runtime priv/native/download-reader; do
              [[ $(cat "$service_dir/$entry") == "$version" ]] || return 91
            done
          fi
          print -rn -- "$version" > "$test_root/loaded"
          ;;
        *) return 92 ;;
      esac
    }
    kill() {
      [[ -e "$test_root/loaded" ]] && return 0
      [[ -e "$test_root/stopping" ]] || return 1
      local remaining=$(cat "$test_root/stop-delay")
      if (( remaining > 0 )); then
        print -r -- $((remaining - 1)) > "$test_root/stop-delay"
        return 0
      fi
      rm "$test_root/stopping"
      record process-exited
      return 1
    }
    mix() {
      local version=$(cat version)
      [[ "$MIX_ENV $CLAY_SERVICE" == 'dev true' ]] || return 93
      case "$1" in
        deps.get)
          record "deps:$version"; mkdir -p deps; print -rn -- "$version" > deps/runtime
          fail_once deps || return
          ;;
        compile)
          record "compile:$version"
          mkdir -p _build/service/dev priv/native
          print -rn -- "$version" > _build/service/dev/runtime
          print -rn -- "$version" > priv/native/download-reader
          if [[ "$version" == new ]]; then fail_once compile || return; fi
          if [[ "$version" == old && "$recovery_failure" == compile && ! -e "$test_root/recovery-failed" ]]; then
            touch "$test_root/recovery-failed"; record recovery-failure:compile; return 43
          fi
          if [[ "$version" == old && "$recovery_failure" == compile-persistent ]]; then return 43; fi
          if [[ "$version" == old && "$recovery_failure" == signal-* ]]; then
            builtin kill -${recovery_failure#signal-} $$
            record compile-step-finished
            return 43
          fi
          record "compile-ok:$version"
          ;;
        assets.setup) record "assets-setup:$version"; fail_once assets-setup || return ;;
        assets.deploy)
          record "assets-build:$version"; mkdir -p priv/static; print -rn -- "$version" > priv/static/runtime
          fail_once assets-build || return
          ;;
        ecto.migrate) record "migrate:$version"; fail_once migrate || return ;;
        *) return 94 ;;
      esac
    }
    npm() {
      local version=$(cat version)
      record "npm:$3:$version"
      mkdir -p "$3/node_modules"
      print -rn -- "$version" > "$3/node_modules/runtime"
      if [[ "$3" == assets ]]; then fail_once assets-npm || return; else fail_once sdk-npm || return; fi
    }
    cp() {
      if [[ "$*" == *'/previous/_build'* ]]; then fail_once backup || return; fi
      command cp "$@"
    }
    mv() {
      if [[ "$*" == *'/checkout/deps '* ]]; then fail_once dependency-install || return; fi
      command mv "$@"
    }
    sleep() {
      local count=$(cat "$test_root/sleeps" 2>/dev/null || print 0)
      (( count < 150 )) || { print 'recovery did not converge'; exit 99; }
      print -r -- $((count + 1)) > "$test_root/sleeps"
    }
    curl() {
      local version=$(cat "$test_root/loaded")
      if [[ "$version" == new && "$failure" == readiness ]]; then print 503; return; fi
      if [[ "$version" == old && "$recovery_failure" == readiness-persistent && -e "$test_root/failed" ]]; then
        record readiness-failed:old; print 503; return
      fi
      if [[ "$version" == old && "$recovery_failure" == readiness && -e "$test_root/failed" ]]; then
        local count=$(cat "$test_root/readiness" 2>/dev/null || print 0)
        print -r -- $((count + 1)) > "$test_root/readiness"
        if (( count < 2 )); then print 503; return; fi
      fi
      record "health:$version"
      print 200
    }
    #{helpers}
    #{body}
    """

    {output, exit_code} =
      System.cmd("/bin/zsh", ["-c", script, "update-test", tmp, failure, recovery_failure],
        stderr_to_stdout: true
      )

    %{
      output: output,
      exit: exit_code,
      previous: previous,
      target: target,
      head: git!(primary, ["rev-parse", "HEAD"]),
      branch: git!(primary, ["branch", "--show-current"]),
      dirty: git!(primary, ["status", "--porcelain", "--untracked-files=no"]),
      loaded:
        if(File.exists?(Path.join(tmp, "loaded")), do: File.read!(Path.join(tmp, "loaded"))),
      backups: Path.wildcard(Path.join(tmp, "clay-update.*/previous")),
      artifacts:
        Enum.map(artifacts, fn directory ->
          name = if directory == "priv/native", do: "download-reader", else: "runtime"
          File.read!(Path.join([primary, directory, name]))
        end),
      events: File.read!(Path.join(tmp, "events")) |> String.split("\n", trim: true)
    }
  end

  defp git!(directory, args) do
    {output, exit_code} = System.cmd("git", args, cd: directory, stderr_to_stdout: true)
    assert exit_code == 0, output
    String.trim(output)
  end
end
