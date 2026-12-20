defmodule ClayWeb.StudioCommandsTest do
  use Clay.TestCase, async: true
  @moduletag area: :ui
  alias ClayWeb.Project.Commands

  defp context(overrides \\ %{}) do
    Map.merge(
      %{
        project: %{parent_id: nil},
        objects: [%{id: "part"}, %{id: "lid"}],
        selected: "part",
        model_url: "/model.stl",
        area: nil,
        hosted: false,
        allowance: true,
        guide: true,
        laser: true
      },
      overrides
    )
  end

  @tag spec: "clay.studio_shell.destinations"
  test "every registry command resolves a known event, concrete argument or real viewer tool" do
    for ctx <- [context(), context(%{area: %{id: "draft"}}), context(%{hosted: true})],
        command <- Commands.registry(ctx) do
      assert is_binary(command.label)
      assert is_boolean(command.available?)
      if !command.available?, do: assert(is_binary(command.reason))
      assert %Phoenix.LiveView.JS{ops: ops} = Commands.action(command.action)

      for ["push", %{event: event} = args] <- ops do
        assert ClayWeb.ProjectLive.event_owner(event), event
        assert is_map(args[:value] || %{})
        assert Clay.MCP.Parity.table()[event], event
      end
    end

    commands = Commands.registry(context())
    assert Enum.uniq_by(commands, & &1.id) == commands

    assert Enum.any?(
             commands,
             &(&1.action == {:event, "texture_open", %{id: "part"}} && &1.available?)
           )
  end

  @tag spec: "clay.studio_shell.destinations"
  test "read-only draft, missing selection and hosted conditions do not expose edit commands" do
    for ctx <- [
          context(%{area: %{id: "draft"}}),
          context(%{selected: "foreign"}),
          context(%{hosted: true})
        ] do
      commands = Map.new(Commands.registry(ctx), &{&1.id, &1})
      refute commands["texture"].available?
      refute commands["view-colors"].available?
      refute commands["view-split"].available?
    end

    draft = Map.new(Commands.registry(context(%{area: %{id: "draft"}})), &{&1.id, &1})

    for id <- ~w(add plugins render texture view-arrange view-colors view-split),
        do: refute(draft[id].available?)

    hosted = Map.new(Commands.registry(context(%{hosted: true})), &{&1.id, &1})

    for id <- ~w(print plugins add render model comparisons antigravity view-send view-arrange),
        do: refute(hosted[id].available?)

    for id <- ~w(talk parts tune checks history usage projects view-fit view-bed),
        do: assert(hosted[id].available?)

    assert Commands.viewer_tools() |> Enum.sort() ==
             ~w(arrange bed colors dims explode fit full hide isolate labels measure motion move photo point ref rotate scale section send split surface view wire)
  end

  @tag spec: "clay.studio_shell.direct_cad"
  test "Auto-arrange and Fit to bed stay in the command list on Local Main" do
    local = Map.new(Commands.registry(context()), &{&1.id, &1})
    assert local["view-arrange"].available?
    assert local["fit-to-bed"].available?
    assert local["fit-to-bed"].action == {:event, "fit_to_bed", %{id: "part"}}

    for ctx <- [context(%{area: %{id: "draft"}}), context(%{hosted: true})] do
      commands = Map.new(Commands.registry(ctx), &{&1.id, &1})
      refute commands["view-arrange"].available?
      refute commands["fit-to-bed"].available?
    end
  end

  @tag spec: "clay.studio_feedback.pending"
  test "async command destinations retain busy availability after acknowledgement" do
    commands =
      Map.new(Commands.registry(context(%{rendering: true, fit_running: true})), &{&1.id, &1})

    refute commands["render"].available?
    refute commands["fit-check"].available?
    assert commands["checks"].available?
  end
end
