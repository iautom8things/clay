defmodule Clay.Agent.NamerTest do
  # The workspace, the agent CLI and the namer are app config.
  # shared: application config claude, namer, workspace is global
  use Clay.DataCase, async: false
  @moduletag area: :agent
  @moduletag :integration

  alias Clay.{Agent, Chat, Export, History, Project, Projects}
  alias Clay.Agent.Namer

  describe "the name" do
    test "a title is Clay's draft while marked so, or, from before the mark, the first words" do
      first = "I want to print something for a halloween party"
      old = &%Project{slug: "p", dir: "/p", title: &1}

      assert Namer.draft?(old.("I want to print something for"), first)
      assert Namer.draft?(old.("I want to print something for 2"), first)
      assert Namer.draft?(old.("New project 3"), first)
      refute Namer.draft?(old.("Halloween critters"), first)
      assert Namer.draft?(%{old.("My friend wants to make this") | auto_title: true}, first)
      refute Namer.draft?(%{old.("New project") | auto_title: false}, first)
    end

    test "a name is one short line with a letter or digit, never a SKIP" do
      assert Namer.clean(~s("halloween critters."\n)) == "Halloween critters"
      assert Namer.clean("“Flexi bat”") == "Flexi bat"
      assert Namer.clean("SKIP") == nil
      assert Namer.clean("…") == nil

      assert Namer.clean("Gancho para bici en tabla de 19 mm") ==
               "Gancho para bici en tabla de 19 mm"

      assert Namer.clean(String.duplicate("very ", 10) <> "long name") == nil
      assert Namer.clean(nil) == nil
    end

    test "the prompt has the first request, the latest when it differs, and the agent's replies" do
      assert Namer.prompt("a flexi bat", "a flexi bat") == "The person asked:\na flexi bat"

      assert Namer.prompt("I want to print something", "four halloween critters") =~
               "Their latest message:\nfour halloween critters"

      assert Namer.prompt("Here are some photos.", nil, ["I made the Tic-Tac-Boo set", "Moved"]) ==
               "The person asked:\nHere are some photos.\n\n" <>
                 "The design agent replied, oldest first:\n- I made the Tic-Tac-Boo set\n- Moved"
    end

    test "export files follow the title" do
      assert Projects.slugify("Pequeña caja, 40 mm") == "pequena_caja_40_mm"

      project = %Project{slug: "i_want_to_print", dir: "/p", title: "Halloween critters"}
      assert Project.stem(project) == "halloween_critters"
      assert Export.file(project) == "/p/export/halloween_critters.3mf"
      assert Project.stem(%{project | title: "🎃"}) == "i_want_to_print"
    end
  end

  describe "a folder that follows its name" do
    setup do
      tmp = Path.join(System.tmp_dir!(), "clay_folder_#{System.pid()}_#{System.unique_integer()}")
      workspace = Application.get_env(:clay, :workspace)
      Application.put_env(:clay, :workspace, Path.join(tmp, "ws"))

      on_exit(fn ->
        Application.put_env(:clay, :workspace, workspace)
        Clay.TestTasks.settle_and_rm_rf!(tmp)
      end)

      {:ok, project} = Projects.create(Projects.local_scope(), "I want a bat", auto_title: true)
      %{project: Projects.update(project, title: "Flexi bat", move_folder: true), tmp: tmp}
    end

    test "moves to the title's name, row and all", %{project: p} do
      assert {:ok, moved} = Projects.move_to_title(p)
      assert Path.basename(moved.dir) == "flexi_bat"
      refute File.exists?(p.dir)
      assert File.regular?(Path.join(moved.dir, "i_want_a_bat.scad"))
      assert %{dir: dir, move_folder: false, moved_from: from} = Projects.get!(p.id)
      assert {dir, from} == {moved.dir, p.dir}
    end

    test "takes the next free name, and stays put once it has one", %{project: p} do
      File.mkdir_p!(Path.join(Path.dirname(p.dir), "flexi_bat"))
      assert {:ok, %{dir: dir} = moved} = Projects.move_to_title(p)
      assert Path.basename(dir) == "flexi_bat_2"
      assert {:ok, %{dir: ^dir}} = Projects.move_to_title(%{moved | title: "Flexi bat 2"})
    end

    test "an explicit move refreshes its directory and sessions but keeps the requested title", %{
      project: p
    } do
      assert {:ok, moved} = Projects.move_to_title(p)
      Projects.update(moved, agent_sessions: %{"claude" => "latest-session"})
      assert {:ok, renamed} = Projects.move_to_title(%{p | title: "Flexi turtle"})
      assert Path.basename(renamed.dir) == "flexi_turtle"
      assert renamed.agent_sessions == %{"claude" => "latest-session"}
      refute File.exists?(moved.dir)
      assert File.regular?(Path.join(renamed.dir, p.main))
    end

    @tag spec: "agents.proposals.pick"
    test "a copied Claude conversation uses the CLI's physical directory through an alias", %{
      tmp: tmp
    } do
      saved_config = System.get_env("CLAUDE_CONFIG_DIR")
      config = Path.join(tmp, "claude")
      System.put_env("CLAUDE_CONFIG_DIR", config)

      on_exit(fn ->
        if saved_config,
          do: System.put_env("CLAUDE_CONFIG_DIR", saved_config),
          else: System.delete_env("CLAUDE_CONFIG_DIR")
      end)

      real = Path.join(tmp, "physical")
      for name <- ["fork", "parent"], do: File.mkdir_p!(Path.join(real, name))
      linked = Path.join(tmp, "alias")
      File.ln_s!(real, linked)

      key = fn dir ->
        {physical, 0} = System.cmd("/bin/pwd", ["-P"], cd: dir)
        physical |> String.trim() |> String.replace(~r/[^a-zA-Z0-9]/, "-")
      end

      session = "34b69247-858f-46f5-b82c-6f6d232694ba.jsonl"
      source = Path.join([config, "projects", key.(Path.join(real, "fork")), session])
      File.mkdir_p!(Path.dirname(source))
      File.write!(source, "conversation bytes")

      assert :ok =
               Clay.Agent.Claude.copy_session(
                 Path.join(linked, "fork"),
                 Path.join(linked, "parent"),
                 Path.rootname(session)
               )

      destination = Path.join([config, "projects", key.(Path.join(real, "parent")), session])
      assert File.read!(destination) == "conversation bytes"
      assert File.read!(source) == "conversation bytes"
    end

    test "carries Claude's saved sessions, so the next turn resumes", %{project: p, tmp: tmp} do
      config = System.get_env("CLAUDE_CONFIG_DIR")
      System.put_env("CLAUDE_CONFIG_DIR", Path.join(tmp, "claude"))
      on_exit(fn -> if config, do: System.put_env("CLAUDE_CONFIG_DIR", config) end)

      key = fn dir ->
        {physical, 0} = System.cmd("/bin/pwd", ["-P"], cd: dir)
        physical |> String.trim() |> String.replace(~r/[^a-zA-Z0-9]/, "-")
      end

      session = Path.join([tmp, "claude/projects", key.(p.dir), "s1.jsonl"])
      File.mkdir_p!(Path.dirname(session))
      File.write!(session, "{}")

      Namer.move_folder(p)

      moved = Projects.get!(p.id)
      assert File.regular?(Path.join([tmp, "claude/projects", key.(moved.dir), "s1.jsonl"]))
    end
  end

  describe "a first turn" do
    setup do
      tmp = Path.join(System.tmp_dir!(), "clay_namer_#{System.pid()}_#{System.unique_integer()}")
      saved = for key <- [:workspace, :claude, :namer], do: {key, Application.get_env(:clay, key)}
      Application.put_env(:clay, :workspace, Path.join(tmp, "ws"))
      Application.put_env(:clay, :namer, enabled: true, folder_delay: 0)

      on_exit(fn ->
        for {key, value} <- saved, do: Application.put_env(:clay, key, value)
        History.settle()
        File.rm_rf(tmp)
      end)

      # The small model's call has --no-session-persistence; a turn writes down
      # its prompt and replies in a session the next turn resumes.
      cli = Path.join(tmp, "claude")
      File.mkdir_p!(tmp)
      name = Jason.encode!(%{"is_error" => false, "result" => "Halloween critters."})

      reply = %{
        "type" => "assistant",
        "message" => %{"content" => [%{"type" => "text", "text" => "On it"}]}
      }

      File.write!(cli, """
      #!/bin/sh
      case "$*" in
        *--no-session-persistence*) echo '#{name}' ;;
        *) echo "$*" >> '#{tmp}/turns.log'
           echo '{"type":"system","subtype":"init","session_id":"s1"}'
           echo '#{Jason.encode!(reply)}'; echo '{"type":"result","is_error":false}' ;;
      esac
      """)

      File.chmod!(cli, 0o755)
      Application.put_env(:clay, :claude, cli)

      request = "I want to print something for a halloween party"

      {:ok, project} =
        Projects.create(Projects.local_scope(), Projects.draft_title(request), auto_title: true)

      start_supervised!({Agent, project.slug})
      Chat.subscribe(Project.key(project))
      %{project: project, request: request, tmp: tmp}
    end

    test "names the project from its request, then its folder follows", %{
      project: p,
      request: request,
      tmp: tmp
    } do
      assert p.title == "I want to print something for"

      Agent.send_message(p.id, request)
      assert_receive {:agent, :idle}, 10_000

      moved = moved(p.id, p.dir)
      assert %{title: "Halloween critters", auto_title: false, move_folder: false} = moved
      assert moved.dir == Path.join(Path.dirname(p.dir), "halloween_critters")
      assert Export.file(moved) == Path.join(moved.dir, "export/halloween_critters.3mf")
      refute File.exists?(p.dir)

      # The agent's session remembers the old folder, so its next turn hears where it is.
      Agent.send_message(p.id, "make them bigger")
      assert_receive {:agent, :idle}, 10_000

      assert File.read!(Path.join(tmp, "turns.log")) =~
               "Clay renamed this project's folder: it is #{moved.dir} now, no longer #{p.dir}."

      assert Projects.get!(p.id).moved_from == nil
    end
  end

  # The name and the move each say {:project, :renamed}, in either order with the turn's end.
  defp moved(id, dir, tries \\ 3) do
    assert_receive {:project, :renamed}, 10_000
    project = Projects.get!(id)
    if project.dir == dir and tries > 1, do: moved(id, dir, tries - 1), else: project
  end
end
