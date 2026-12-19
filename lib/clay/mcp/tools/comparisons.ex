defmodule Clay.MCP.Tools.Comparisons do
  @moduledoc "The agent's view of the project's Compare rounds, plus owner-mode take_proposal."
  @behaviour Clay.MCP.ToolGroup

  import Clay.MCP.ToolGroup
  alias Clay.Proposals
  alias Clay.Proposals.Round

  @impl Clay.MCP.ToolGroup
  def definitions do
    [
      tool(
        "list_comparisons",
        """
        The project's open and recent Compare rounds, where several agents each built the person's request in a hidden copy. For each round: the request, when it started and whether Main changed since. For each agent: letter, model, state, summary, changed parts, any question it asked, whether it can be taken or why not, and its copy's folder under .clay/proposals.
        """,
        %{}
      ),
      tool(
        "take_proposal",
        """
        Take a proposal from a Compare round into this project's Main design (owner mode only). Pass `proposal` as a contender letter (e.g. "A", "B") or proposal UUID, and optionally `round_id` (defaults to the latest open round).
        """,
        %{
          proposal: %{
            type: "string",
            description: "Contender letter (A, B, ...) or proposal UUID to take."
          },
          round_id: %{
            type: "string",
            description: "Optional Compare round UUID. Defaults to the latest open round."
          },
          switch_agent: %{
            type: "boolean",
            description:
              "Whether to switch the project's active agent to the taken proposal (default true)."
          }
        },
        ~w(proposal)
      )
    ]
  end

  @impl Clay.MCP.ToolGroup
  def run("list_comparisons", _args, project),
    do: text(Clay.Proposals.Briefing.text(project))

  def run("take_proposal", args, project) do
    cond do
      not Clay.Hosted.owner_mode?() ->
        error(Clay.Hosted.message())

      not is_nil(project.parent_id) ->
        error("take_proposal only runs on the main project, not inside a proposal contender.")

      true ->
        with {:ok, round} <- resolve_round(project, args["round_id"]),
             {:ok, proposal, letter} <- resolve_proposal(round, args["proposal"]),
             switch? = Map.get(args, "switch_agent", true),
             {:ok, _round} <-
               Proposals.pick(project, round.id, proposal.id, switch_agent: switch?) do
          text("Took proposal #{letter} (#{proposal.id}) into Main.")
        else
          {:error, reason} -> error(reason)
        end
    end
  end

  defp resolve_round(project, id) when is_binary(id) and id != "" do
    case Proposals.round(project, id) do
      %Round{} = round -> {:ok, round}
      nil -> {:error, "No comparison with id #{id}."}
    end
  end

  defp resolve_round(project, _id) do
    case Proposals.latest_open_round(project) do
      %Round{} = round -> {:ok, round}
      nil -> {:error, "This project has no open comparison round."}
    end
  end

  defp resolve_proposal(%Round{proposals: proposals}, target)
       when is_binary(target) and target != "" do
    normalized = String.trim(target)
    upper = String.upcase(normalized)

    proposals
    |> Enum.with_index()
    |> Enum.find(fn {p, idx} -> p.id == normalized or Round.letter(idx) == upper end)
    |> case do
      {p, idx} -> {:ok, p, Round.letter(idx)}
      nil -> {:error, "No proposal matching #{inspect(target)} in this comparison."}
    end
  end

  defp resolve_proposal(_round, _target),
    do: {:error, "Pass `proposal` as a contender letter (A, B, ...) or proposal UUID."}
end
