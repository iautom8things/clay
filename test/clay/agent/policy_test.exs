defmodule Clay.Agent.PolicyTest do
  use Clay.TestCase, async: true
  @moduletag area: :agent

  alias Clay.Agent.Policy

  setup do
    root = Path.join(System.tmp_dir!(), "clay-policy-#{System.unique_integer([:positive])}")
    dir = Path.join(root, "project")
    temp = Path.join(root, "temporary")
    File.mkdir_p!(temp)
    File.mkdir_p!(Path.join(dir, ".clay/drafts/d1"))
    File.write!(Path.join(dir, "main.scad"), "cube(10);\n")
    File.ln_s!(Path.join(dir, "main.scad"), Path.join(dir, "alias.scad"))
    on_exit(fn -> File.rm_rf!(root) end)

    facts = %{
      cwd: dir,
      main_files: [".clay/scene.json", "main.scad"],
      write_roots: [temp],
      mcp_tools: []
    }

    %{dir: dir, facts: facts, temp: temp}
  end

  defp claude(tool, input), do: Policy.from_claude(%{"tool_name" => tool, "tool_input" => input})

  @tag spec: "clay.drafting_rule.claude_asks_per_call"
  test "Claude's file and shell calls get Clay's draft rule", %{
    dir: dir,
    facts: facts,
    temp: temp
  } do
    for {tool, input, expected} <- [
          {"Edit", %{"file_path" => Path.join(dir, "main.scad")}, :deny},
          {"Write", %{"file_path" => "main.scad"}, :deny},
          {"MultiEdit", %{"file_path" => Path.join(dir, "alias.scad")}, :deny},
          {"Write", %{"file_path" => Path.join(dir, ".clay/scene.json")}, :deny},
          {"Write", %{"file_path" => Path.join(dir, ".clay/drafts/d1/lid.scad")}, :allow},
          {"Write", %{"file_path" => Path.join(dir, "brand_new.scad")}, :deny},
          {"Write", %{"file_path" => Path.join(dir, "parts/brand_new.scad")}, :allow},
          {"Write", %{"file_path" => Path.join(temp, "scratch.scad")}, :allow},
          {"Write", %{"file_path" => Path.join(Path.dirname(dir), "outside.scad")}, :deny},
          {"Edit", %{"file_path" => Path.join(dir, ".clay/drafts/../../main.scad")}, :deny},
          {"NotebookEdit", %{"notebook_path" => Path.join(dir, "main.scad")}, :deny},
          {"Write", %{}, :deny},
          {"Write", %{"file_path" => 42}, :deny},
          {"Glob", %{"pattern" => "*"}, :allow},
          {"Bash", %{"command" => "cat > main.scad <<'EOF'\ncube(1);\nEOF"}, :deny},
          {"Bash", %{"command" => "echo 'cube(1);' >> #{dir}/main.scad"}, :deny},
          {"Bash", %{"command" => "sed -i '' 's/10/20/' main.scad"}, :deny},
          {"Bash", %{"command" => "cp .clay/drafts/d1/lid.scad main.scad"}, :deny},
          {"Bash", %{"command" => "rm -f ./main.scad"}, :deny},
          {"Bash", %{"command" => "cat main.scad 2>/dev/null"}, :allow},
          {"Bash", %{"command" => "cp main.scad .clay/drafts/d1/main.scad"}, :allow},
          {"Bash", %{"command" => "openscad -o #{temp}/out.stl main.scad"}, :allow},
          {"Bash", %{"command" => "echo hi > notes.txt && ls"}, :allow},
          {"Bash", %{"command" => "cat > lid.scad <<'EOF'\ncube(1);\nEOF"}, :deny},
          {"Bash", %{"command" => "python3 gen.py > #{dir}/lid.scad"}, :deny},
          {"Bash", %{"command" => "cp main.scad backup.scad"}, :deny},
          {"Bash", %{"command" => "python3 gen.py > parts/lid.scad"}, :allow},
          {"Bash", %{"command" => "cat main.scad > .clay/drafts/d1/lid.scad"}, :allow},
          {"Bash", %{"command" => "cd .clay/drafts/d1 && cat > lid.scad <<'EOF'\ncube(1);\nEOF"},
           :allow},
          {"Bash", %{"command" => "cd .clay/drafts/d1 && sed -i '' 's/1/2/' main.scad"}, :allow},
          {"Bash", %{"command" => "cd #{dir}/.clay/drafts/d1/ && cat > new.scad"}, :allow},
          {"Bash", %{"command" => "pushd .clay/drafts/d1; echo x > main.scad; popd"}, :allow},
          {"Bash", %{"command" => "cd .clay/drafts/d1 && cat lid.scad > #{dir}/main.scad"},
           :deny},
          {"Bash", %{"command" => "cd .clay && echo 'cube(1);' > #{dir}/lid.scad"}, :deny},
          {"Bash", %{}, :deny}
        ] do
      assert {^expected, reason} = Policy.decide(facts, claude(tool, input)),
             "#{tool} #{inspect(input)}"

      assert is_binary(reason) and reason != ""
    end
  end

  @tag spec: "clay.drafting_rule.claude_asks_per_call"
  test "a refused Main write names the file and the way to a draft", %{facts: facts} do
    assert {:deny, reason} = Policy.decide(facts, claude("Edit", %{"file_path" => "main.scad"}))
    assert reason =~ "main.scad is part of the main design"
    assert reason =~ "open_draft"
  end

  @tag spec: "clay.drafting_rule.one_policy"
  test "an ACP shell command gets the same rule as Claude's Bash", %{dir: dir, facts: facts} do
    for {input, claude_command, expected} <- [
          {%{"CommandLine" => "echo 'cube(1);' > main.scad"}, "echo 'cube(1);' > main.scad",
           :deny},
          {%{"command" => ["sed", "-i", "''", "s/1/2/", "#{dir}/main.scad"]},
           "sed -i '' s/1/2/ #{dir}/main.scad", :deny},
          {%{"CommandLine" => "echo x > .clay/drafts/d1/lid.scad"},
           "echo x > .clay/drafts/d1/lid.scad", :allow},
          {%{"CommandLine" => "curl -sS https://example.com -o /tmp/page.html"},
           "curl -sS https://example.com -o /tmp/page.html", :allow}
        ] do
      acp = Policy.from_acp(%{"name" => "run_command", "kind" => "execute", "rawInput" => input})
      assert {^expected, _} = Policy.decide(facts, acp), inspect(input)
      assert {^expected, _} = Policy.decide(facts, claude("Bash", %{"command" => claude_command}))
    end

    elsewhere = Path.join(dir, ".clay/drafts/d1")

    for {cwd, expected} <- [{dir, :deny}, {elsewhere, :allow}] do
      call = %{
        "kind" => "execute",
        "rawInput" => %{"CommandLine" => "echo x > main.scad", "Cwd" => cwd}
      }

      assert {^expected, _} = Policy.decide(facts, Policy.from_acp(call)), cwd
    end
  end

  @tag spec: "clay.drafting_rule.claude_asks_per_call"
  test "tools that name no file run, and a project's own turn writes outside it", %{
    dir: dir,
    facts: facts
  } do
    for call <- [
          claude("Agent", %{"prompt" => "Measure the lid"}),
          claude("Skill", %{"skill" => "pdf"}),
          claude("mcp__jira__search", %{"jql" => "project = X"}),
          Policy.from_acp(%{"name" => "browser_subagent", "kind" => "other"}),
          Policy.from_acp(%{"name" => "generate_image", "kind" => "other"})
        ] do
      assert {:allow, _} = Policy.decide(facts, call), inspect(call)
    end

    outside = Path.join(Path.dirname(dir), "outside.scad")
    project = %{facts | write_roots: Policy.write_roots(%{parent_id: nil})}
    assert {:allow, _} = Policy.decide(project, claude("Write", %{"file_path" => outside}))
    assert {:deny, _} = Policy.decide(project, claude("Write", %{"file_path" => "main.scad"}))
    assert {:deny, _} = Policy.decide(facts, claude("Write", %{"file_path" => outside}))
  end

  @tag spec: "clay.drafting_rule.root_scad_is_main"
  test "a shell write to a new root .scad is refused under its own name", %{facts: facts} do
    assert {:deny, reason} =
             Policy.decide(facts, claude("Bash", %{"command" => "cat main.scad > lid.scad"}))

    assert reason =~ "This command writes lid.scad"
  end

  @tag spec: "clay.drafting_rule.sdk_guard"
  test "main_file names the Main file a write would change", %{dir: dir, facts: facts} do
    for {path, main} <- [
          {"main.scad", "main.scad"},
          {Path.join(dir, "alias.scad"), "main.scad"},
          {Path.join(dir, "brand_new.scad"), "brand_new.scad"},
          {Path.join(dir, ".clay/scene.json"), ".clay/scene.json"},
          {Path.join(dir, ".clay/drafts/d1/lid.scad"), nil},
          {"/tmp/scratch.py", nil},
          {Path.join(dir, "../main.scad"), nil},
          {42, nil}
        ] do
      assert Policy.main_file(facts, path) == main, inspect(path)
    end
  end

  @tag spec: "clay.drafting_rule.one_policy"
  test "ACP calls and Claude calls reach the same decision", %{dir: dir, facts: facts} do
    acp = facts
    main = Path.join(dir, "main.scad")
    draft = Path.join(dir, ".clay/drafts/d1/lid.scad")

    for {acp_call, claude_call} <- [
          {%{"kind" => "edit", "locations" => [%{"path" => main}]},
           claude("Edit", %{"file_path" => main})},
          {%{"kind" => "edit", "rawInput" => %{"file_path" => draft}},
           claude("Write", %{"file_path" => draft})}
        ] do
      assert elem(Policy.decide(acp, Policy.from_acp(acp_call)), 0) ==
               elem(Policy.decide(facts, claude_call), 0)
    end

    assert {:deny, _} = Policy.decide(acp, Policy.from_acp(%{"kind" => "execute"}))

    for {who, call} <- [
          {facts, claude("WebFetch", %{"url" => "https://makerworld.com/en/models/1"})},
          {facts, claude("WebSearch", %{"query" => "domino tile size"})},
          {acp, Policy.from_acp(%{"name" => "read_url_content", "kind" => "fetch"})},
          {acp, Policy.from_acp(%{"name" => "search_web", "kind" => "search"})},
          {acp, Policy.from_acp(%{"kind" => "fetch", "title" => "Fetch a page"})}
        ] do
      assert Policy.decide(who, call) == {:allow, "Allowed: reading the web."}, inspect(call)
    end

    for acp_call <- [
          %{"name" => "search_web", "kind" => "execute"},
          %{"name" => "read_url_content", "kind" => "edit", "locations" => [%{"path" => main}]},
          %{"kind" => "fetch", "locations" => [%{"path" => main}]}
        ] do
      assert {:deny, _} = Policy.decide(acp, Policy.from_acp(acp_call)), inspect(acp_call)
    end

    assert {:deny, _} =
             Policy.decide(
               acp,
               Policy.from_acp(%{"kind" => "edit", "locations" => [%{"path" => draft}, %{}]})
             )
  end

  test "owner mode allows direct Main edits and shell commands while keeping proposal fork isolation",
       %{dir: dir, facts: facts, temp: temp} do
    owner_facts = Map.merge(facts, %{owner_mode: true, proposal?: false})
    outside = Path.join(Path.dirname(dir), "outside.scad")

    for call <- [
          claude("Edit", %{"file_path" => Path.join(dir, "main.scad")}),
          claude("Write", %{"file_path" => Path.join(dir, "brand_new.scad")}),
          claude("Write", %{"file_path" => outside}),
          claude("Bash", %{"command" => "rm -rf ./main.scad && echo 'cube(2);' > main.scad"}),
          Policy.from_acp(%{
            "kind" => "edit",
            "locations" => [%{"path" => Path.join(dir, "main.scad")}]
          }),
          Policy.from_acp(%{
            "kind" => "execute",
            "rawInput" => %{"CommandLine" => "echo x > main.scad"}
          })
        ] do
      assert {:allow, _} = Policy.decide(owner_facts, call), inspect(call)
    end

    # Proposal contenders in owner mode can edit their own Main and tmp, but never escape their fork.
    proposal_facts = Map.merge(facts, %{owner_mode: true, proposal?: true, write_roots: [temp]})

    assert {:allow, _} =
             Policy.decide(
               proposal_facts,
               claude("Edit", %{"file_path" => Path.join(dir, "main.scad")})
             )

    assert {:allow, _} =
             Policy.decide(
               proposal_facts,
               claude("Write", %{"file_path" => Path.join(dir, "brand_new.scad")})
             )

    assert {:allow, _} =
             Policy.decide(
               proposal_facts,
               claude("Write", %{"file_path" => Path.join(temp, "scratch.scad")})
             )

    assert {:deny, _} =
             Policy.decide(proposal_facts, claude("Write", %{"file_path" => outside}))

    assert {:deny, _} =
             Policy.decide(
               proposal_facts,
               Policy.from_acp(%{"kind" => "edit", "locations" => [%{"path" => outside}]})
             )
  end
end
