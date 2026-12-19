defmodule ClayWeb.Project.Areas do
  @moduledoc "The draft switcher and its read-only parts and options."
  use ClayWeb, :html

  attr :hosted, :boolean, default: false
  attr :areas, :list, required: true
  attr :proposals, :list, default: []
  attr :area, :any, default: nil
  attr :area_agent, :string, default: nil
  attr :id, :string, default: "area-switcher"
  attr :project_id, :string, default: nil
  attr :turn, :string, default: nil

  def switcher(assigns) do
    ~H"""
    <nav
      :if={!@hosted}
      id={@id}
      class="shell-places glass-strong"
      popover="auto"
      role="menu"
      aria-label="Design views"
      phx-hook="AreaSwitcher"
      data-project={@project_id}
      data-turn={@turn}
    >
      <.chip
        id="area-main"
        variant="filter"
        selected={is_nil(@area)}
        phx-click={pick(@id)}
        phx-value-area="main"
      >
        Main
      </.chip>
      <.chip
        :for={draft <- @areas}
        id={"area-#{draft.id}"}
        variant="filter"
        selected={@area != nil && @area.id == draft.id}
        dot={(@area_agent == draft.id && "var(--k-agent)") || nil}
        phx-click={pick(@id)}
        phx-value-area={draft.id}
      >
        {draft.name}
        <span :if={@area_agent == draft.id} class="shell-live-dot" aria-hidden="true"></span>
      </.chip>
      <.chip
        :for={proposal <- @proposals}
        id={"area-proposal-#{proposal.id}"}
        variant="filter"
        selected={@area != nil && @area.id == "proposal-#{proposal.id}"}
        phx-click={pick(@id)}
        phx-value-area={"proposal-#{proposal.id}"}
      >
        {ClayWeb.Project.Compare.label(
          if Enum.any?(@proposals, fn other ->
               other.id != proposal.id && other.backend == proposal.backend &&
                 other.model == proposal.model
             end),
             do: proposal,
             else: %{proposal | effort: nil}
        )}
      </.chip>
    </nav>
    """
  end

  attr :area, :map, required: true
  attr :project, :any, required: true

  def panel(assigns) do
    ~H"""
    <div id="area-panel" class="area-panel">
      <.notice :if={@area.rendering?} id="area-rendering" tone="note">Rendering this draft</.notice>
      <.empty_state
        :if={@area.objects == [] && !@area.rendering?}
        id="area-empty"
        icon="hero-cube"
        title="Nothing here yet"
      />
      <.group :if={@area.objects != []} header="Parts">
        <.list_row
          :for={object <- @area.objects}
          id={"area-object-#{object["id"]}"}
          title={object["name"] || object["id"]}
          subtitle={details(object)}
        >
          <:trailing>
            <.badge :if={object["error"] || object["carve_failed"]} tone="fail">
              {object["error"] || "Carve failed"}
            </.badge>
            <.badge :for={warning <- object["warnings"] || []} tone="warn">{warning}</.badge>
          </:trailing>
        </.list_row>
      </.group>
      <section :if={@area.options != []} aria-label="Options">
        <h2 class="text-headline">Options</h2>
        <div class="area-options">
          <ClayWeb.Chat.Pad.tile
            :for={item <- @area.options}
            id={"area-option-#{item["id"]}"}
            item={item}
            project={@project}
            action={
              JS.push("pad_open", value: %{area: @area.id, item: item["item_id"] || item["id"]})
            }
          />
        </div>
      </section>
      <.button
        :if={@area.id && !Map.has_key?(@area, :proposal)}
        id="area-pad"
        variant="tinted"
        size="sm"
        phx-click={JS.push("pad_open", value: %{area: @area.id})}
      >
        Pictures and notes
      </.button>
    </div>
    """
  end

  defp pick(id) do
    JS.dispatch("k:select", detail: %{group: "##{id}", attr: "aria-pressed", confirm: true})
    |> JS.push("area_pick", loading: "##{id} [data-server-selected], #place-trigger")
    |> JS.dispatch("clay:place-picked")
  end

  defp details(object) do
    role =
      if object["role"] == "context",
        do: "Context",
        else: Phoenix.Naming.humanize(object["role"] || "part")

    case object["bbox"] do
      %{"size" => size} -> role <> " · " <> Enum.map_join(size, " × ", &mm/1) <> " mm"
      _ -> role
    end
  end

  defp mm(n) when is_number(n) and n >= 100, do: to_string(round(n))

  defp mm(n) when is_number(n),
    do:
      :erlang.float_to_binary(Float.round(n * 1.0, 1), decimals: 1) |> String.trim_trailing(".0")
end
