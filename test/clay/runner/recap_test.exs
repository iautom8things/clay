defmodule Clay.Runner.RecapTest do
  use Clay.TestCase, async: true
  @moduletag area: :runner

  alias Clay.Agent.Codex.Hosted
  alias Clay.Project
  alias Clay.Runner.Recap

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    %{project: %Project{slug: "recap", dir: tmp}}
  end

  test "entries are cut to 2,000 bytes without NUL, and the newest kept within 12,000 of lines" do
    recap = Recap.add([], :user, "make a box\0")
    assert recap == [{:user, "make a box"}]
    assert Recap.add(recap, :agent, "") == recap

    # A cut never splits a character.
    [{:agent, long}] = Recap.add([], :agent, String.duplicate("é", 1_500))
    assert byte_size(long) == 2_000 and String.valid?(long)

    # Each prints as a 2,000-byte line: "You: ", 1,994 bytes and a newline.
    recap =
      Enum.reduce(?a..?j, [], &Recap.add(&2, :agent, <<&1>> <> String.duplicate("x", 1_993)))

    assert length(recap) == 6
    assert {:agent, "ex" <> _} = hd(recap)
    assert {:agent, "jx" <> _} = List.last(recap)
  end

  test "the prompt names what came before, oldest first, and asks to carry on" do
    prompt =
      []
      |> Recap.add(:user, "make a box")
      |> Recap.add(:tool, "render")
      |> Recap.add(:agent, "Here is the box.\n\n1. Snap lid\n2. Hinged lid")
      |> Recap.add(:user, "2")
      |> Recap.add(:tool, "render")
      |> Recap.prompt("2")

    assert prompt =~ ~r/^Clay started this conversation over: the last one grew larger/

    assert prompt =~
             "User: make a box\nYou ran: render\nYou: Here is the box.\n\n1. Snap lid\n2. Hinged lid\n" <>
               "User: 2\nYou ran: render\n\n"

    assert String.ends_with?(prompt, "Carry on from the user's last message.")
  end

  test "the turn's own message goes in whole, even once the turn's later entries pushed it out" do
    message = String.duplicate("make the lid thicker ", 500)
    recap = [] |> Recap.add(:user, "make a box") |> Recap.add(:user, message)
    assert [_, {:user, cut}] = recap
    assert byte_size(cut) == 2_000

    prompt = Recap.prompt(recap, message <> "\0")
    assert prompt =~ "User: make a box\nUser: #{message}\n\nCarry on"

    pushed =
      Enum.reduce(1..6, recap, &Recap.add(&2, :tool, "#{&1}" <> String.duplicate("x", 1_990)))

    refute Enum.any?(pushed, &match?({:user, _}, &1))

    prompt = Recap.prompt(pushed, message)
    assert prompt =~ "oldest first:\n\nUser: #{message}\nYou ran: 2x"
    assert prompt =~ "You ran: 6x"
  end

  test "it survives the checkpoint file; anything else the agent leaves there reads as empty",
       %{project: project} do
    recap = Recap.add([{:user, "make a box"}], :agent, "Done.")
    assert Recap.read(project) == []
    assert :ok = Recap.write(project, recap)
    assert Recap.read(project) == recap

    path = Path.join(Hosted.home(project), "clay-recap.json")

    for planted <- [
          "not json",
          ~s({"user": "a map"}),
          ~s([["user", "ok"], ["system", "a role it never writes"]]),
          ~s([["user", 1]]),
          Jason.encode!([["user", String.duplicate("x", 70_000)]])
        ] do
      File.write!(path, planted)
      assert Recap.read(project) == [], planted
    end

    # A read cuts and keeps the newest as adding them would.
    entries = for n <- 1..20, do: ["agent", "#{n}" <> String.duplicate("x", 2_500)]
    File.write!(path, Jason.encode!(entries))

    assert Recap.read(project) ==
             Enum.reduce(entries, [], fn [_role, text], recap ->
               Recap.add(recap, :agent, text)
             end)

    # A link in its place is replaced, not written through.
    outside = Path.join(project.dir, "outside.txt")
    File.write!(outside, "kept")
    File.rm!(path)
    File.ln_s!(outside, path)
    assert Recap.read(project) == []
    assert :ok = Recap.write(project, recap)
    assert File.read!(outside) == "kept"
    assert Recap.read(project) == recap
  end
end
