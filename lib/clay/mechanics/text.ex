defmodule Clay.Mechanics.Text do
  @moduledoc """
  The mechanics report in words (docs/ASSEMBLY.md 3.6): what `check_assembly`
  says, and the one-line summaries the turn guard and the app reuse.
  """

  @last "Findings are advice. Report them once and export when asked, even with open findings; explain each moving part's job in the guide."
  @sides %{
    [0, -1, 0] => "front",
    [0, 1, 0] => "back",
    [-1, 0, 0] => "left",
    [1, 0, 0] => "right",
    [0, 0, 1] => "top",
    [0, 0, -1] => "bottom"
  }
  @verbs %{
    "slide" => "slides in",
    "hinge" => "fits on its hinge",
    "snap" => "snaps on",
    "press" => "presses in",
    "glue" => "is glued on",
    "screw" => "screws in",
    "thread" => "screws on",
    "heat_set" => "is set in with the iron",
    "drop" => "drops in",
    "place" => "goes on"
  }

  @doc "The full check text, ending with the reminder line when there are errors or warnings."
  @spec check(String.t(), map()) :: String.t()
  def check(name, report) do
    issues = report["issues"] || []
    numbered = Enum.with_index(issues, 1)

    sections =
      for {sev, title} <- [{"error", "Errors"}, {"warning", "Warnings"}, {"info", "Notes"}],
          mine = Enum.filter(numbered, fn {i, _} -> i["severity"] == sev end),
          mine != [] do
        "#{title}:\n" <> Enum.map_join(mine, "\n", fn {i, n} -> "#{n}. #{issue(i)}" end)
      end

    [
      "Assembly check of #{name}: #{headline(report)}",
      sections,
      joints(report["joints"] || []),
      sequence(report["sequence"]),
      if(Enum.any?(issues, &(&1["severity"] in ~w(error warning))), do: @last)
    ]
    |> List.flatten()
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join("\n")
  end

  @doc "`3 errors, 1 warning. 7 parts, 3 hardware, 7 joints.`"
  @spec headline(map()) :: String.t()
  def headline(report) do
    report["summary"]
    |> to_string()
    |> String.replace(
      ~r/; (assembles in \d+ steps?|can't be assembled in any order found)\.$/,
      "."
    )
  end

  @doc "One issue as a line: message, then `[code, state]`, then the fix."
  @spec issue(map()) :: String.t()
  def issue(i) do
    tag = Enum.reject([i["code"], i["state"]], &is_nil/1) |> Enum.join(", ")
    fix = if i["fix"], do: " Fix: #{lower_first(i["fix"])}", else: ""
    "#{i["message"]} [#{tag}]#{fix}"
  end

  defp lower_first(<<c::utf8, rest::binary>>), do: String.downcase(<<c::utf8>>) <> rest
  defp lower_first(s), do: s

  defp joints([]), do: nil

  defp joints(rows) do
    "Joints: " <> Enum.map_join(rows, "; ", &joint/1) <> "."
  end

  defp joint(%{"status" => "unverified"} = j), do: "#{j["id"]} not verified"

  defp joint(j) do
    details =
      case j do
        %{"flex" => %{} = f} -> flex(f)
        _ -> (j["checks"] || []) |> Enum.map(& &1["detail"]) |> Enum.join(", ")
      end

    status = if j["status"] == "ok", do: "ok", else: "has problems"
    if details == "", do: "#{j["id"]} #{status}", else: "#{j["id"]} #{status} (#{details})"
  end

  @doc """
  A compliant joint's measured numbers in one clause (docs/COMPLIANCE.md 6.5):
  `stand_pin: 2 prongs 7.1 mm, bends 0.25 mm, 1.7 % of 2.0 % once at the tight end, 11 N in, 20 N out`.
  """
  @spec flex(map()) :: String.t()
  def flex(%{"kind" => "living_hinge"} = f) do
    web = join([mm(f["thickness_mm"]), mm(f["length_mm"])], " x ")

    [
      "living hinge" <> if(web == "", do: "", else: " #{web} web"),
      f["angle_deg"] && "#{num(f["angle_deg"])}°",
      strain(f),
      f["material"] && String.upcase(f["material"])
    ]
    |> clause()
  end

  def flex(%{"kind" => kind} = f) when kind in ~w(spring bistable) do
    [
      if(kind == "spring", do: "printed spring", else: "bistable switch"),
      f["apex_mm"] && "apex #{mm(f["apex_mm"])}",
      strain(f),
      f["rate_n_mm"] && "#{num(f["rate_n_mm"])} N/mm"
    ]
    |> clause()
  end

  def flex(%{"kind" => kind} = f) do
    [
      join([feature(kind, f["catches"]), mm(f["length_mm"]) || ring(f)], " "),
      f["deflection_mm"] && "bends #{mm(f["deflection_mm"])}",
      strain(f) && strain(f) <> " at the tight end",
      f["push_n"] && "#{num(f["push_n"])} N in",
      pull(f)
    ]
    |> clause()
    |> then(&if(f["body"], do: "#{f["body"]}: #{&1}", else: &1))
  end

  # A row from before the measurements: strain against the limit and the push.
  def flex(f) do
    push = if f["push_n"], do: ", #{num(f["push_n"])} N to push", else: ""
    "strain #{num(f["strain"] * 100)} % of #{num(f["limit"] * 100)} %#{push}"
  end

  defp feature(kind, n) do
    n = if is_integer(n) and n > 0, do: n, else: 1

    word =
      case kind do
        "annular" -> "ring"
        "clip" -> "jaw"
        "torsion" -> "torsion bar"
        "fins" -> "fin"
        "crush_ribs" -> "crush rib"
        _ -> "prong"
      end

    if n == 1, do: "1 #{word}", else: "#{n} #{word}s"
  end

  defp ring(%{"d_mm" => d}) when is_number(d), do: "d #{mm(d)}"
  defp ring(_), do: nil

  defp strain(%{"strain" => s, "limit" => l} = f) when is_number(s) and is_number(l),
    do: "#{pct(s)} of #{pct(l)} #{basis(f["basis"], f["kind"])}"

  defp strain(_), do: nil

  defp basis("once", _), do: "once"
  defp basis("repeat", _), do: "reused"

  defp basis("cycles " <> n, kind) do
    flexes = if kind == "living_hinge", do: "folds", else: "flexes"

    case Integer.parse(n) do
      {k, _} -> "for #{thousands(k)} #{flexes}"
      :error -> "for #{n} #{flexes}"
    end
  end

  defp basis(_, _), do: ""

  defp pull(%{"pull_n" => n}) when is_number(n), do: "#{num(n)} N out"
  defp pull(%{"push_n" => p}) when is_number(p), do: "locks"
  defp pull(_), do: nil

  defp pct(x), do: "#{:erlang.float_to_binary(x * 100.0, decimals: 1)} %"

  defp mm(n) when is_number(n) do
    r = Float.round(n * 1.0, 2)
    s = :erlang.float_to_binary(r, decimals: 2) |> String.trim_trailing("0")
    String.trim_trailing(s, ".") <> " mm"
  end

  defp mm(_), do: nil

  defp thousands(n) when n >= 1000,
    do:
      "#{thousands(div(n, 1000))},#{String.pad_leading(Integer.to_string(rem(n, 1000)), 3, "0")}"

  defp thousands(n), do: Integer.to_string(n)

  defp join(parts, sep) do
    case Enum.reject(parts, &is_nil/1) do
      [] -> nil
      parts -> Enum.join(parts, sep)
    end
  end

  defp clause(parts), do: parts |> Enum.reject(&(&1 in [nil, ""])) |> Enum.join(", ")

  defp sequence(%{"ok" => true, "steps" => steps}) do
    "Assembles in #{length(steps)} step#{if length(steps) == 1, do: "", else: "s"}: " <>
      Enum.map_join(steps, "; ", &step/1) <> "."
  end

  defp sequence(%{"ok" => false, "stuck" => stuck}),
    do: "Can't be assembled in any order found: " <> Enum.join(List.wrap(stuck), " ")

  defp sequence(_), do: nil

  @doc "`3 detent goes on from the front, then down 8 mm`."
  @spec step(map()) :: String.t()
  def step(%{"base" => true, "direction" => nil} = s), do: "#{s["n"]} #{ids(s)} (base)"

  def step(s) do
    # A two-leg move reads "goes in from the front, then down 8 mm", with the action after it.
    {verb, tail} =
      case s["then"] do
        nil -> {verb(s), ""}
        _ -> {"goes in", if(s["action"] in ~w(place drop), do: "", else: " (#{s["action"]})")}
      end

    base = if s["base"], do: " (base)", else: ""
    hand = if s["bench"], do: ", in the hand", else: ""

    "#{s["n"]} #{ids(s)} #{verb}#{from_side(s["direction"])}#{then(s["then"])}#{tail}#{hand}#{force(s)}#{base}"
  end

  # "snaps into stand" when the piece that moves is what bends (a pin into its hole), "snaps
  # onto snap_pin_1 and snap_pin_2" when what it goes on bends.
  defp verb(%{"action" => "snap", "to" => [_ | _] = to} = s),
    do: "snaps #{if s["into"], do: "into", else: "onto"} #{and_words(to)}"

  defp verb(s), do: Map.get(@verbs, s["action"], "goes on")

  defp force(%{"force_n" => n} = s) when is_number(n) do
    catches = Enum.sum(for c <- s["catches"] || [], do: c["count"] || 0)
    many = if length(s["joints"] || []) > 1 and catches > 1, do: "#{catches} catches, ", else: ""
    " (#{many}#{num(n * 1.0)} N)"
  end

  defp force(_), do: ""

  defp and_words([one]), do: one
  defp and_words(list), do: Enum.join(Enum.drop(list, -1), ", ") <> " and " <> List.last(list)

  defp ids(%{"with" => [_ | _] = with, "objects" => [first | _]}),
    do: "#{first}, with #{and_words(with)} in it,"

  defp ids(s), do: Enum.join(s["objects"], " + ")

  defp from_side(nil), do: ""

  defp from_side([x, y, z]) do
    case side([-x, -y, -z]) do
      nil -> " along [#{Enum.map_join([x, y, z], ", ", &num/1)}]"
      side -> " from the #{side}"
    end
  end

  defp then(%{"direction" => d, "distance_mm" => mm}) do
    word =
      case side(d) do
        "top" -> "up"
        "bottom" -> "down"
        nil -> "on"
        s -> "toward the #{s}"
      end

    ", then #{word} #{num(mm)} mm"
  end

  defp then(_), do: ""

  @doc """
  The side a world direction points to (`front` is -Y), two sides for a
  diagonal (`top right`), or nil when it points nowhere in particular.
  """
  @spec side([number()]) :: String.t() | nil
  def side([x, y, z]) do
    n = :math.sqrt(x * x + y * y + z * z)

    named =
      for {[a, b, c], name} <-
            Enum.sort_by(@sides, fn {[a, b, c], _} -> -abs(a * x + b * y + c * z) end),
          (a * x + b * y + c * z) / max(n, 1.0e-12) > 0.38,
          do: name

    case named do
      [one] -> one
      [first, second] -> "#{vertical(first, second)}"
      _ -> nil
    end
  end

  # "top right" rather than "right top".
  defp vertical(a, b) when b in ~w(top bottom), do: "#{b} #{a}"
  defp vertical(a, b), do: "#{a} #{b}"

  defp num(n) when is_float(n) do
    r = Float.round(n, 1)
    r = if r == 0, do: 0.0, else: r
    r |> :erlang.float_to_binary(decimals: 1) |> String.trim_trailing(".0")
  end

  defp num(n), do: to_string(n)

  @doc "The first `n` errors as one sentence each, for a follow-up turn."
  @spec errors(map(), pos_integer()) :: String.t()
  def errors(report, n \\ 3) do
    report["issues"]
    |> List.wrap()
    |> Enum.filter(&(&1["severity"] == "error"))
    |> Enum.take(n)
    |> Enum.with_index(1)
    |> Enum.map_join(" ", fn {i, k} -> "#{k}. #{i["message"]}" end)
  end
end
