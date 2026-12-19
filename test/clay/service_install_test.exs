defmodule Clay.ServiceInstallTest do
  use Clay.TestCase, async: true
  @moduletag area: :runner
  @moduletag :tmp_dir
  @moduletag spec: "clay.local_service.mode"

  require Record
  Record.defrecordp(:xmlElement, Record.extract(:xmlElement, from_lib: "xmerl/include/xmerl.hrl"))
  Record.defrecordp(:xmlText, Record.extract(:xmlText, from_lib: "xmerl/include/xmerl.hrl"))

  test "install forwards CODEX_HOME and sibling overrides and preserves them across reinstalls",
       %{
         tmp_dir: tmp
       } do
    home = Path.join(tmp, "home")
    primary = Path.join(tmp, "primary")
    File.mkdir_p!(home)
    File.mkdir_p!(Path.join(primary, ".git"))
    plist = Path.join([home, "Library", "LaunchAgents", "com.iautom8things.clay.plist"])

    codex_home = Path.join(home, ".codex-team")
    claude_dir = Path.join(home, ".claude & <personal>")
    mcp_token = ~S"tok\t&<1>"
    override_codex = ~S"/tmp/codex\t&<team>"

    run_install!(tmp)
    fresh_env = plist_env!(plist)
    assert fresh_env["CLAY_SERVICE"] == "true"
    assert fresh_env["CLAUDE_CONFIG_DIR"] == Path.join(home, ".claude")
    refute Map.has_key?(fresh_env, "CODEX_HOME")
    refute Map.has_key?(fresh_env, "CLAY_MCP_TOKEN")

    run_install!(tmp, %{
      "CLAUDE_CONFIG_DIR" => claude_dir,
      "CLAY_MCP_TOKEN" => mcp_token,
      "CODEX_HOME" => codex_home
    })

    seeded_env = plist_env!(plist)
    assert seeded_env["CLAY_SERVICE"] == "true"
    assert seeded_env["CLAUDE_CONFIG_DIR"] == claude_dir
    assert seeded_env["CLAY_MCP_TOKEN"] == mcp_token
    assert seeded_env["CODEX_HOME"] == codex_home

    # Unset and empty shell values preserve the installed plist values.
    run_install!(tmp)
    assert plist_env!(plist) == seeded_env

    run_install!(tmp, %{"CODEX_HOME" => ""})
    assert plist_env!(plist) == seeded_env

    # A shell override replaces CODEX_HOME while leaving siblings untouched, and
    # survives a follow-up reinstall without double-escaping XML entities.
    run_install!(tmp, %{"CODEX_HOME" => override_codex})
    overridden_env = plist_env!(plist)
    assert overridden_env["CODEX_HOME"] == override_codex
    assert overridden_env["CLAUDE_CONFIG_DIR"] == claude_dir
    assert overridden_env["CLAY_MCP_TOKEN"] == mcp_token

    run_install!(tmp)
    assert plist_env!(plist) == overridden_env

    # Removing the plist (as uninstall does) drops saved overrides on the next install.
    File.rm!(plist)
    run_install!(tmp)
    reinstalled_env = plist_env!(plist)
    assert reinstalled_env["CLAY_SERVICE"] == "true"
    assert reinstalled_env["CLAUDE_CONFIG_DIR"] == Path.join(home, ".claude")
    refute Map.has_key?(reinstalled_env, "CODEX_HOME")
    refute Map.has_key?(reinstalled_env, "CLAY_MCP_TOKEN")
  end

  defp run_install!(tmp, extra_env \\ %{}) do
    source = File.read!("bin/clay")
    [env_fn] = Regex.run(~r/service_env\(\) \{.*?\n\}/s, source)
    [escape_fn] = Regex.run(~r/xml_escape\(\) \{.*?\n\}/s, source)
    [overrides_fn] = Regex.run(~r/service_overrides\(\) \{.*?\n\}/s, source)
    [path_fn] = Regex.run(~r/service_path\(\) \{.*?\n\}/s, source)
    [_, install_body] = Regex.run(~r/\n  install\)\n(.*?)\n    ;;/s, source)

    script = """
    set -euo pipefail
    HOME="$1/home"
    ROOT="$1/primary"
    LABEL=com.iautom8things.clay
    PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
    LOG="$1/clay.log"
    PORT=4747
    TS=(true)
    launchctl() { return 0; }
    plist_buddy() {
      if [[ -x /usr/libexec/PlistBuddy ]]; then
        /usr/libexec/PlistBuddy "$@"
      else
        local key=${2#Print :EnvironmentVariables:}
        local content
        content=$(<"$3")
        if [[ $content =~ "<key>${key}</key>[[:space:]]*<string>([^<]*)</string>" ]]; then
          local val=${match[1]}
          val=${val//&lt;/<}
          val=${val//&gt;/>}
          val=${val//&amp;/&}
          print -rn -- "$val"
        else
          return 1
        fi
      fi
    }
    #{String.replace(env_fn, "/usr/libexec/PlistBuddy", "plist_buddy")}
    #{escape_fn}
    #{overrides_fn}
    #{path_fn}
    #{install_body}
    """

    env_args =
      ["-i", "PATH=/usr/bin:/bin"] ++
        Enum.map(extra_env, fn {k, v} -> "#{k}=#{v}" end) ++
        ["/bin/zsh", "-fc", script, "install-test", tmp]

    {output, status} = System.cmd("/usr/bin/env", env_args, stderr_to_stdout: true)
    assert status == 0, output
  end

  defp plist_env!(plist_path) do
    {doc, _rest} =
      plist_path
      |> File.read!()
      |> String.to_charlist()
      |> :xmerl_scan.string(fetch_fun: fn _dtd, state -> {:ok, {:string, ~c""}, state} end)

    top_dict =
      doc
      |> element_children()
      |> Enum.find(&(xmlElement(&1, :name) == :dict))

    env_dict =
      top_dict
      |> dict_pairs()
      |> Map.new()
      |> Map.fetch!("EnvironmentVariables")

    pairs = dict_pairs(env_dict)
    keys = Enum.map(pairs, &elem(&1, 0))
    assert keys == Enum.uniq(keys), "duplicate plist EnvironmentVariables keys: #{inspect(keys)}"

    Map.new(pairs, fn {key, value_el} ->
      assert xmlElement(value_el, :name) == :string
      {key, element_text(value_el)}
    end)
  end

  defp dict_pairs(dict_el) do
    dict_el
    |> element_children()
    |> Enum.chunk_every(2)
    |> Enum.map(fn [key_el, value_el] ->
      assert xmlElement(key_el, :name) == :key
      {element_text(key_el), value_el}
    end)
  end

  defp element_children(el) do
    el
    |> xmlElement(:content)
    |> Enum.filter(&Record.is_record(&1, :xmlElement))
  end

  defp element_text(el) do
    el
    |> xmlElement(:content)
    |> Enum.filter(&Record.is_record(&1, :xmlText))
    |> Enum.map_join(&to_string(xmlText(&1, :value)))
  end
end
