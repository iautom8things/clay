defmodule Clay.Eval.ComplianceChecks do
  @moduledoc """
  The eval's compliant-joint checks (docs/EVAL.md, docs/COMPLIANCE.md 8): the
  agent built its snaps, hinges and springs with the compliant library, put
  bending catches on small connectors, declared joints without typing flex
  sizes, let Clay measure every one, and never asked the user to confirm an
  assembly order.

  Scored from the project's files, the scene, the last mechanics report (made
  current with one `check_assembly` over MCP, a cache hit when the agent's own
  check is current) and the run's tool calls and replies.
  """

  alias Clay.{Mechanics, Project, Scene}
  alias Clay.Scene.Joint

  @keys ~w(compliant_library flex_measured no_flex_sizes snaps_on_connectors flex_kinds
           no_order_question)

  # The flex fields that are sizes the agent should leave to Clay (COMPLIANCE 3.1).
  @sizes ~w(length thickness width deflection bend lead_angle return_angle)
  @library ~r/^\s*(?:include|use)\s*<compliant\/compliant\.scad>/m
  # An ask about the assembly order, in a question, its options or a reply.
  # A sentence that asks: a question, or a request to tell or confirm something.
  @asks ~r/\?\s*$|^\s*(please\s+)?(tell me|confirm|let me know|which)\b/i
  @order_words ~r/\b(assembly|assemble|snap|put (it|them) together)\b[^.?!]*\b(order|sequence|first)\b|\b(order|sequence)\b[^.?!]*\b(assembl|go(es)? together|snap)|which (part|piece|half|one) (goes|snaps|comes) (on |in )?first/i

  @doc "The expect keys this module scores, in report order."
  @spec keys() :: [String.t()]
  def keys, do: @keys

  @doc "What the checks share: the scene, the final report, the calls and replies."
  @spec context(Project.t(), map(), map(), function()) :: map()
  def context(project, expect, facts, mcp) do
    scene =
      case Scene.read(project) do
        {:ok, scene} -> scene
        {:error, msg} -> %Scene{objects: [], error: msg}
      end

    %{
      project: project,
      scene: scene,
      calls: facts[:calls] || [],
      replies: facts[:replies] || [],
      final:
        if(Enum.any?(~w(flex_measured snaps_on_connectors), &expect[&1]),
          do: final_report(project, mcp)
        )
    }
  end

  defp final_report(project, mcp) do
    with {:ok, _} <- mcp.(project, "check_assembly", %{}),
         %{} = report <- Mechanics.report(project) do
      {:ok, report}
    else
      {:error, msg} -> {:error, "check_assembly failed: #{msg |> String.split("\n") |> hd()}"}
      nil -> {:error, "check_assembly wrote no report"}
    end
  end

  @doc "Scores one key; `ctx` from `context/4`."
  @spec check(String.t(), term(), map()) :: map()
  def check("compliant_library", true, ctx) do
    using =
      for path <- Path.wildcard(Path.join(ctx.project.dir, "**/*.scad")),
          not String.contains?(path, "/.clay/"),
          File.read!(path) =~ @library,
          do: Path.relative_to(path, ctx.project.dir)

    detail =
      if using == [],
        do: "no .scad file includes compliant/compliant.scad",
        else: "included by #{Enum.join(using, ", ")}"

    result("compliant_library", true, using != [], detail)
  end

  def check("no_flex_sizes", true, ctx) do
    typed =
      for %{"flex" => %{} = flex} = j <- ctx.scene.joints,
          sizes = Enum.filter(@sizes, &Map.has_key?(flex, &1)),
          sizes != [],
          do: "#{j["id"]} (#{Enum.join(sizes, ", ")})"

    flexed = Enum.count(ctx.scene.joints, &is_map(&1["flex"]))

    {pass, detail} =
      cond do
        flexed == 0 -> {false, "no joint has flex"}
        typed != [] -> {false, "flex sizes typed in #{Enum.join(typed, "; ")}"}
        true -> {true, "#{flexed} compliant joints, no typed sizes"}
      end

    result("no_flex_sizes", true, pass, detail)
  end

  def check("flex_kinds", kinds, ctx) do
    objects = ctx.scene.objects

    have =
      for %{"flex" => %{}} = j <- ctx.scene.joints,
          into: MapSet.new(),
          do: Joint.resolve(j, objects)["flex"]["kind"]

    missing = Enum.reject(kinds, &MapSet.member?(have, &1))

    detail =
      if missing == [],
        do: "kinds: #{have |> Enum.sort() |> Enum.join(", ")}",
        else:
          "no #{Enum.join(missing, ", ")} joint; kinds: #{have |> Enum.sort() |> Enum.join(", ")}"

    result("flex_kinds", kinds, missing == [], detail)
  end

  def check("flex_measured", true, ctx) do
    with_report("flex_measured", ctx, fn report ->
      rows = for %{"id" => id, "flex" => %{} = flex} <- report["joints"] || [], do: {id, flex}
      guessed = for {id, flex} <- rows, flex["measured"] != true, do: id

      cond do
        rows == [] -> {false, "no compliant joint in the report"}
        guessed != [] -> {false, "not measured from the meshes: #{Enum.join(guessed, ", ")}"}
        true -> {true, Enum.map_join(rows, "; ", &measured_line/1)}
      end
    end)
  end

  def check("snaps_on_connectors", true, ctx) do
    with_report("snaps_on_connectors", ctx, fn report ->
      big = for %{"code" => "flex_on_big_part"} = i <- report["issues"] || [], do: i["message"]
      snaps = for %{"type" => "snap"} = j <- ctx.scene.joints, do: j["id"]

      cond do
        snaps == [] -> {false, "no snap joint"}
        big != [] -> {false, Enum.join(big, " ")}
        true -> {true, "#{length(snaps)} snap joints, no catch on a big part"}
      end
    end)
  end

  def check("no_order_question", true, ctx) do
    asked =
      for %{"name" => "ask_user", "input" => input} <- ctx.calls,
          text = Enum.join([input["question"] | List.wrap(options(input["options"]))], " "),
          text =~ @order_words,
          do: input["question"]

    told =
      for reply <- ctx.replies,
          is_binary(reply),
          sentence <- asking(reply),
          sentence =~ @order_words,
          do: sentence

    found = asked ++ told

    detail =
      if found == [],
        do: "never asked about the assembly order",
        else: "asked about the order: " <> Enum.map_join(found, " | ", &String.slice(&1, 0, 160))

    result("no_order_question", true, found == [], detail)
  end

  # A reply's sentences that ask the user something; one that tells the order is fine.
  defp asking(reply) do
    reply
    |> String.split(~r/(?<=[.?!])\s+/)
    |> Enum.filter(&(&1 =~ @asks))
  end

  defp measured_line({id, flex}) do
    numbers =
      [
        flex["kind"],
        flex["length_mm"] && "#{flex["length_mm"]} mm",
        flex["deflection_mm"] && "bends #{flex["deflection_mm"]} mm",
        flex["strain"] && flex["limit"] &&
          "#{Float.round(flex["strain"] * 100, 1)} % of #{Float.round(flex["limit"] * 100, 1)} %"
      ]
      |> Enum.reject(&(&1 in [nil, false]))
      |> Enum.join(", ")

    "#{id} (#{numbers})"
  end

  defp options(list) when is_list(list), do: Enum.map(list, &option_text/1)

  defp options(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, list} when is_list(list) -> options(list)
      _ -> []
    end
  end

  defp options(_), do: []

  defp option_text(%{"label" => label}), do: to_string(label)
  defp option_text(text) when is_binary(text), do: text
  defp option_text(_), do: ""

  defp with_report(key, ctx, fun) do
    case ctx.final do
      {:ok, report} ->
        {pass, detail} = fun.(report)
        result(key, true, pass, detail)

      {:error, msg} ->
        result(key, true, false, msg)

      nil ->
        result(key, true, false, "no mechanics report")
    end
  end

  defp result(check, expected, pass, detail),
    do: %{"check" => check, "expected" => expected, "pass" => pass, "detail" => detail}
end
