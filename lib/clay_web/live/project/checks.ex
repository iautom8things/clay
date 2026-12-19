defmodule ClayWeb.Project.Checks do
  @moduledoc "Findings for the selected feed. Missing measurements remain unknown."
  use ClayWeb, :html
  alias ClayWeb.GuideComponents
  alias ClayWeb.Project.Live.Checks, as: LiveChecks

  attr :tab, :string, required: true
  attr :guide, :any, required: true
  attr :guide_step, :integer, required: true
  attr :project, :any, required: true
  attr :jobs, :list, required: true
  attr :area, :any, required: true
  attr :objects, :list, required: true
  attr :manifest, :any, required: true
  attr :fit, :any, required: true
  attr :fit_basis, :any, required: true
  attr :printability, :map, required: true
  attr :export, :any, required: true
  attr :loading, :boolean, default: false

  def panel(assigns) do
    rows =
      if assigns.area,
        do: assigns.area.objects,
        else: (assigns.manifest || %{})["objects"] || []

    data =
      if assigns.area,
        do: Map.get(assigns.area, :checks, %{}),
        else: %{
          mechanics: assigns.guide && assigns.guide.report,
          printability: assigns.printability,
          export: assigns.export
        }

    assigns =
      assign(assigns,
        data: data,
        feed_id: if(assigns.area, do: feed_id(assigns.area), else: "main"),
        rows: rows,
        labels: Map.new(rows, &{&1["id"], part_name(&1)}),
        feed: if(assigns.area, do: assigns.area.name, else: "Main"),
        fit_stale:
          LiveChecks.fit_stale?(assigns.fit, assigns.fit_basis, assigns.objects, assigns.manifest)
      )

    ~H"""
    <section :if={@tab == "checks"} id="checks-panel" class="shell-checks" aria-label="Checks">
      <div id="checks-feed" class="text-footnote text-label-2">
        {@feed}
      </div>
      <p class="text-footnote text-label-2">Checks advise. You can print with warnings.</p>
      <div
        :if={@loading && !@area}
        id="checks-loading"
        role="status"
        class="flex items-center gap-2.5 py-2 text-subhead text-label-2"
      >
        <.ring size="sm" label="Loading checks" /> Checking mechanics and export…
      </div>
      <.group header="Fit">
        <.list_row
          id="checks-fit"
          title={fit_label(@fit, @area)}
          subtitle={if @fit_stale && !@area, do: "Stale · geometry changed since this check"}
        >
          <:trailing>
            <.button
              :if={!@area}
              id="checks-run-fit"
              size="sm"
              disabled={ClayWeb.ChatOnly.on?() || @fit == :running}
              loading={@fit == :running}
              phx-click="check_fit"
            >
              Check fit
            </.button>
          </:trailing>
        </.list_row>
        <.list_row
          :for={pair <- fit_pairs(@fit, @area)}
          id={"checks-fit-#{pair["other"]}-#{pair["part"]}"}
          title={"#{part_label(@labels, pair["other"])} · #{part_label(@labels, pair["part"])}"}
          subtitle={pair_label(pair["status"])}
        >
          <:trailing>
            <.button
              :if={!@fit_stale && is_map(@fit) && @fit["replay_url"]}
              id={"checks-fit-replay-#{pair["other"]}-#{pair["part"]}"}
              variant="plain"
              size="sm"
              data-check-replay={replay_target(@project, @feed_id, @fit, pair)}
            >
              Replay fit
            </.button>
          </:trailing>
        </.list_row>
      </.group>
      <.group header="Mechanics">
        <.finding
          id="checks-mechanics"
          report={@data[:mechanics]}
          project={@project}
          feed={@feed_id}
          rows={@rows}
          labels={@labels}
        />
      </.group>
      <.group header="Printability">
        <.empty_state
          :if={@data[:printability] in [nil, %{}]}
          id="checks-printability-empty"
          title="No measured printability report"
          icon="hero-cube"
        />
        <div :for={{id, result} <- @data[:printability] || %{}} id={"checks-printability-#{id}"}>
          <.list_row title={part_label(@labels, id)} subtitle={result_label(result)}>
            <:trailing>
              <.badge :if={match?({:ok, _}, result)} tone="note">Measured</.badge>
            </:trailing>
          </.list_row>
          <.finding
            :if={match?({:ok, _}, result)}
            id={"checks-report-#{id}"}
            report={elem(result, 1)}
            project={@project}
            feed={@feed_id}
            rows={@rows}
            object={id}
            labels={@labels}
          />
        </div>
      </.group>
      <.group header="Export">
        <.finding id="checks-export" report={@data[:export]} labels={@labels} />
      </.group>
      <.button
        :if={!@area && @guide}
        id="checks-guide"
        variant="plain"
        phx-click="tab"
        phx-value-tab="assemble"
      >
        Assembly guide
      </.button>
    </section>
    <GuideComponents.assemble_tab
      :if={@tab == "assemble" and @guide}
      status={@guide}
      step={@guide_step}
      project={@project}
      jobs={@jobs}
    />
    """
  end

  attr :id, :string, required: true
  attr :report, :any, required: true

  attr :project, :map, default: %{}
  attr :feed, :string, default: "main"
  attr :rows, :list, default: []
  attr :object, :string, default: nil
  attr :labels, :map, default: %{}

  def finding(assigns) do
    ids =
      [
        assigns.object
        | Enum.flat_map((assigns.report || %{})["issues"] || [], &(&1["objects"] || []))
      ]
      |> Enum.filter(&is_binary/1)
      |> Enum.uniq()

    targets =
      for id <- ids,
          target =
            LiveChecks.target(assigns.project, assigns.feed, assigns.rows, assigns.report, id),
          target,
          do: target

    assigns =
      assign(assigns,
        targets: targets,
        replay: finding_replay(assigns.project, assigns.feed, assigns.report, assigns.object)
      )

    ~H"""
    <div id={@id} class="shell-finding" data-stale={@report && @report["stale"] && "true"}>
      <p :if={!@report}>Not measured</p>
      <%= if @report do %>
        <.badge :if={@report["stale"]} tone="warn">Stale · run again for this geometry</.badge>
        <p :for={issue <- @report["issues"] || []}>
          {finding_message(issue, @labels, @report)}
        </p>
        <p :if={(@report["issues"] || []) == []}>No findings in this report</p>
        <.button
          :if={!@report["stale"] && @replay}
          id={"#{@id}-replay"}
          variant="plain"
          size="sm"
          data-check-replay={@replay}
        >
          Show measured check
        </.button>
        <.button
          :for={target <- @targets}
          id={"#{@id}-frame-#{target["id"]}"}
          variant="plain"
          size="sm"
          data-check-target={Jason.encode!(target)}
          title="Frame this checked part. Hover or focus to highlight."
        >
          Show {part_label(@labels, target["id"])}
        </.button>
      <% end %>
    </div>
    """
  end

  defp feed_id(%{proposal: %{}} = area), do: area.id
  defp feed_id(area), do: "draft:" <> area.id

  defp finding_replay(project, feed, %{"replay_url" => url} = report, _object)
       when is_binary(url),
       do: replay_target(project, feed, report)

  defp finding_replay(project, feed, %{"facet_mask" => mask}, object)
       when is_binary(object) do
    with %{"path" => path, "h" => hash, "print_transform" => transform} <- mask,
         url when is_binary(url) <- Clay.Project.url(project, path) do
      Jason.encode!(%{
        project: project.id,
        feed: feed,
        url: url,
        h: hash,
        object: object,
        print_transform: transform
      })
    else
      _ -> nil
    end
  end

  defp finding_replay(_project, _feed, _report, _object), do: nil

  defp replay_target(project, feed, report, pair \\ nil) do
    Jason.encode!(%{
      project: project.id,
      feed: feed,
      url: report["replay_url"],
      pair: pair && "#{pair["other"]}__#{pair["part"]}"
    })
  end

  defp part_name(row) do
    id = row["id"]

    case row["name"] do
      name when is_binary(name) and name != "" and name != id -> name
      _ -> "Part"
    end
  end

  defp part_label(labels, id), do: Map.get(labels, id, "Part")

  defp finding_message(issue, labels, report) do
    labels = Enum.reduce(issue["objects"] || [], labels, &Map.put_new(&2, &1, "Part"))

    labels =
      for hash <- [report["input_hash"], report["render_key"]],
          is_binary(hash) and hash != "",
          reduce: labels do
        labels -> Map.put(labels, hash, "this version")
      end

    message =
      (issue["message"] || "Check needs attention")
      |> then(
        &Regex.replace(
          ~r{(?:[A-Za-z]:[\\/]|(?<![\w])/|\.clay/)[^\s,;)<>]+|\b[\w.-]+/[\w./-]+\.(?:stl|scad|json|png|3mf|step|glb)(?:\?[^\s]*)?}iu,
          &1,
          "the design file"
        )
      )
      |> then(
        &Regex.replace(
          ~r/\b[[:xdigit:]]{64}\b|\b[[:xdigit:]]{8}(?:-[[:xdigit:]]{4}){3}-[[:xdigit:]]{12}\b|\b(?:Geometry\s+)?\d{13,}\b/i,
          &1,
          "this version"
        )
      )

    case Map.keys(labels) do
      [] ->
        message

      ids ->
        pattern =
          Enum.map_join(Enum.sort_by(ids, &String.length/1, :desc), "|", &Regex.escape/1)

        Regex.replace(
          ~r/(?<![\w])(?:#{pattern})(?![\w])/u,
          message,
          &part_label(labels, &1)
        )
    end
  end

  defp pair_label("ok"), do: "Fits"
  defp pair_label("tight"), do: "Tight fit"
  defp pair_label("interferes"), do: "Interference"
  defp pair_label(_), do: "Unknown"

  defp fit_pairs(fit, nil) when is_map(fit), do: fit["pairs"] || []
  defp fit_pairs(_, _), do: []
  defp fit_label(_, area) when not is_nil(area), do: "Inspect this draft's measured reports below"
  defp fit_label(nil, _), do: "Not measured"
  defp fit_label(:running, _), do: "Checking fit"
  defp fit_label({:error, _}, _), do: "Check failed"
  defp fit_label(_, _), do: "Measured fit"
  defp result_label({:ok, report}), do: "#{length(report["issues"] || [])} findings"
  defp result_label(:running), do: "Checking"
  defp result_label({:error, _}), do: "Check failed"
  defp result_label(_), do: "Not measured"
end
