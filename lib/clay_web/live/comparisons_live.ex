defmodule ClayWeb.ComparisonsLive do
  @moduledoc "The person's saved comparisons and per-model record."
  use ClayWeb, :live_view

  alias Clay.Proposals
  alias ClayWeb.Project.Compare

  @impl Phoenix.LiveView
  def mount(_params, _session, socket) do
    ClayWeb.PageLoads.mount(socket, ~p"/comparisons", fn -> load(socket) end)
  end

  defp load(socket) do
    scope = socket.assigns.current_scope
    rounds = Proposals.recent_rounds(scope, 40)
    undone_cache = Map.new(rounds, &{&1.id, &1.undone?})
    league = Proposals.league(scope, undone_cache)

    {:ok,
     socket
     |> assign(page_title: "Comparisons", empty?: rounds == [], league_empty?: league == [])
     |> stream(
       :league,
       Enum.with_index(league) |> Enum.map(fn {row, n} -> Map.put(row, :id, n) end)
     )
     |> stream(:rounds, rounds)}
  end

  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope} class="projects">
      <main id="comparisons" class="projects-page">
        <.nav_bar title="Comparisons">
          <:leading>
            <.button
              id="comparisons-projects"
              navigate={~p"/"}
              variant="plain"
              icon="hero-chevron-left-mini"
            >
              Projects
            </.button>
          </:leading>
        </.nav_bar>
        <.empty_state
          :if={@empty?}
          id="comparisons-empty"
          icon="hero-scale"
          title="Your picks build the record"
        >
          Open a project and choose Compare beside Send. Ask several agents for the same design, then pick the proposal you prefer. Their time, usage and your verdict appear here.
          <:actions>
            <.button id="comparisons-start" navigate={~p"/"} variant="tinted">
              Open a project
            </.button>
          </:actions>
        </.empty_state>
        <section :if={!@league_empty?} aria-label="Model record" class="compare-record">
          <h1 class="text-title-2">Model record</h1>
          <p class="text-footnote text-label-2">
            Your choices across projects. Time, tokens and billed costs are medians of completed first runs. Plan windows are the latest reports, not medians. Missing usage is not zero.
          </p>
          <p class="text-footnote text-label-2 sm:hidden">Swipe across for time and usage.</p>
          <div class="compare-table-wrap">
            <table id="comparisons-league" class="compare-table">
              <thead>
                <tr>
                  <th scope="col">Agent, model and effort</th>
                  <th scope="col">Wins</th>
                  <th scope="col">Entered</th>
                  <th scope="col">Minutes</th>
                  <th scope="col">Usage</th>
                </tr>
              </thead>
              <tbody id="comparisons-models" phx-update="stream">
                <tr :for={{id, row} <- @streams.league} id={id}>
                  <th scope="row">
                    <div class="compare-model-name">{Compare.label(row)}</div>
                    <p
                      :if={row.entered < 5}
                      class="text-footnote font-normal text-label-2"
                    >
                      Too few rounds to say much
                    </p>
                  </th>
                  <td class="compare-num">{Compare.number(row.won)}</td>
                  <td class="compare-num">{Compare.number(row.entered)}</td>
                  <td class="compare-num">{Compare.minutes(row.minutes)}</td>
                  <td class="compare-usage-cell">
                    <p :if={row.usage == []} class="text-footnote text-label-2">Not measured</p>
                    <Compare.usage
                      :for={{metrics, n} <- Enum.with_index(row.usage)}
                      id={"comparison-model-usage-#{row.id}-#{n}"}
                      metrics={metrics}
                      hide_past_reset
                    />
                  </td>
                </tr>
              </tbody>
            </table>
          </div>
        </section>
        <section :if={!@empty?} aria-label="Recent comparisons" class="flex flex-col gap-3">
          <h2 class="text-title-2 font-display">Recent comparisons</h2>
          <div id="comparisons-rounds" phx-update="stream" class="flex flex-col gap-3">
            <div :for={{id, item} <- @streams.rounds} id={id}>
              <.card
                id={"comparison-recent-#{item.id}"}
                variant="on_canvas"
                class="compare-recent-card"
              >
                <div class="flex flex-col gap-3">
                  <.link
                    id={"comparison-open-#{item.id}"}
                    navigate={~p"/p/#{item.project.id}?round=#{item.id}"}
                    class="flex items-start justify-between gap-3 group"
                  >
                    <div class="min-w-0 flex-1 flex flex-col gap-1">
                      <p class="text-headline text-label group-hover:text-tint transition-colors">
                        {item.round.request}
                      </p>
                      <p class="text-footnote text-label-2">{item.project.title}</p>
                      <div class="flex flex-wrap items-center gap-2 pt-1">
                        <.badge :if={item.undone?} tone="warn">Pick undone</.badge>
                        <.badge
                          :if={!item.undone? && Compare.winner(item.round)}
                          tone="pass"
                        >
                          Picked {Compare.label(Compare.winner(item.round))}
                        </.badge>
                        <.badge
                          :if={!item.round.picked_at}
                          tone={if(Compare.active?(item.round), do: "tint", else: "neutral")}
                        >
                          {if Compare.active?(item.round), do: "In progress", else: "No pick recorded"}
                        </.badge>
                        <span
                          :if={
                            Enum.reject(
                              item.round.proposals,
                              &(&1.id == item.round.picked_proposal_id)
                            ) != []
                          }
                          class="text-footnote text-label-2"
                        >
                          vs {Enum.map_join(
                            Enum.reject(
                              item.round.proposals,
                              &(&1.id == item.round.picked_proposal_id)
                            ),
                            ", ",
                            &Compare.label/1
                          )}
                        </span>
                      </div>
                    </div>
                    <.glyph
                      name="hero-chevron-right-micro"
                      class="size-4 text-label-3 shrink-0 mt-1"
                    />
                  </.link>
                  <div class="pt-3 border-t border-separator">
                    <Compare.round_usage
                      id={"comparison-recent-usage-#{item.id}"}
                      round={item.round}
                      hide_past_reset
                    />
                  </div>
                </div>
              </.card>
            </div>
          </div>
        </section>
      </main>
    </Layouts.app>
    """
  end
end
