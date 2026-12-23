defmodule ClayWeb.StoppingStateTest do
  # shared: application config workspace is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui

  import Phoenix.Component, only: [assign: 2]
  alias Phoenix.LiveView.Socket

  setup :register_and_log_in_local_owner

  @tag :tmp_dir
  @tag spec: ["clay.agent_runtime.stopping_feedback", "agents.proposals_multicam.copy_checks"]
  test "Stopping receives comparison lifecycle changes without polling", %{
    scope: scope,
    tmp_dir: tmp
  } do
    alias Clay.{Projects, Proposals, Repo}
    alias ClayWeb.Project.{Compare, Comparison}

    previous = Application.fetch_env!(:clay, :workspace)
    Application.put_env(:clay, :workspace, tmp)
    on_exit(fn -> Application.put_env(:clay, :workspace, previous) end)

    {:ok, parent} = Projects.create(scope, "Stopping parent")
    round = Clay.ProposalFixtures.round!(parent, "Compare")
    [proposal | _] = round.proposals
    fork = proposal.project
    proposal = Repo.update!(Ecto.Changeset.change(proposal, state: :running))

    socket = %Socket{
      transport_pid: self(),
      private: %{live_temp: %{}},
      assigns: %{__changed__: %{}, flash: %{}}
    }

    socket =
      socket
      |> assign(Compare.initial(fork, scope))
      |> assign(
        project: fork,
        current_scope: scope,
        agent: :stopping,
        area: nil,
        contender_subscriptions: %{}
      )
      |> Comparison.refresh()

    assert socket.assigns.comparison_parent_subscription == round.id
    assert socket.assigns.comparison_timer == nil
    assert Comparison.refresh(socket).assigns.comparison_parent_subscription == round.id

    Repo.update!(
      Ecto.Changeset.change(round, pick_state: "failed", pick_error: "Pick interrupted")
    )

    Repo.update!(Ecto.Changeset.change(proposal, state: :done))

    message = {:proposal_round, parent.id, round.id}
    Phoenix.PubSub.broadcast(Clay.PubSub, Proposals.lifecycle_topic(round.id), message)
    assert_receive ^message
    assert {:noreply, refreshed} = Comparison.info(message, socket)
    assert refreshed.assigns.agent == :stopping
    assert refreshed.assigns.compare_error == "Pick interrupted"
    assert refreshed.assigns.comparison_parent_subscription == round.id
    assert refreshed.assigns.comparison_timer == nil
    refute_received :comparison_tick

    idle = refreshed |> assign(agent: :idle) |> Comparison.refresh()
    assert idle.assigns.comparison_parent_subscription == nil
    assert idle.assigns.comparison_timer == nil
  end
end
