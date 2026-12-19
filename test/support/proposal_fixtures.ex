defmodule Clay.ProposalFixtures do
  @moduledoc """
  Persists real comparison rounds through Proposals.start with dispatch disabled.

  This keeps the production baseline, file copies, resolved agent choices, metrics,
  and chat entry. Agent turns and render jobs are unrelated to tests of recovery,
  print sources, and saved rounds, and would make their setup slow and racy.
  Unused contenders are stopped so recovery cannot dispatch them. Callers change
  the state or metrics of the contenders they exercise after creating the round.
  """
  alias Clay.{Proposals, Repo}

  def round!(project, request, backends \\ ["claude", "codex"]) do
    lineup = Enum.map(backends, &%{backend: &1, model: nil, effort: nil})
    {:ok, round} = Proposals.start(project, request, lineup, [], dispatch: false)

    for proposal <- round.proposals do
      proposal
      |> Ecto.Changeset.change(state: :stopped)
      |> Repo.update!()
    end

    Proposals.round(project, round.id)
  end
end
