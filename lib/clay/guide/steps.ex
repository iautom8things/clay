defmodule Clay.Guide.Steps do
  @moduledoc """
  Turns the mechanics check's assembly sequence into the guide's steps, by the
  rules of docs/ASSEMBLY.md section 5.1: Prepare steps for inserts and captive
  magnets, one step per part with the hardware that fastens it, grouped copies,
  titles in words, notes from the joints' purposes and the hardware's install
  notes, and a Check step for every moving joint once everything is in.

  Pure: everything it needs comes in a `Clay.Guide.Context`.
  """

  alias Clay.Guide.Context

  @moving ~w(slide hinge spring)
  @prepare_kinds ~w(insert)
  @screws ~w(screw wood_screw)

  @doc """
  Steps for `sequence_steps` (the report's `sequence.steps`), in assembly
  order, without numbers. Objects that aren't in the scene or are test prints
  are left out, and so is any step left empty.
  """
  @spec build([map()], Context.t()) :: [map()]
  def build(sequence_steps, %Context{} = ctx) do
    seq =
      for s <- sequence_steps,
          objects = Enum.filter(s["objects"] || [], &Context.assembled?(ctx, &1)),
          objects != [],
          step <- split(Map.put(s, "objects", objects), ctx),
          do: step

    {prep, rest} = Enum.split_with(seq, &prepare?(&1, ctx))

    prepare_steps(prep, ctx) ++
      (rest
       |> merge(ctx)
       |> Enum.map_reduce(MapSet.new(), fn d, placed ->
         {finish(d, placed, ctx), Enum.into(d.objects, placed)}
       end)
       |> elem(0)
       |> checks(ctx))
  end

  # A sequence step that moves parts and hardware as one group (a subassembly)
  # becomes one step for its parts and one per hardware object, so inserts are
  # prepared and screws follow the part they fasten.
  defp split(s, ctx) do
    {hw, parts} = Enum.split_with(s["objects"], &Context.hardware?(ctx, &1))

    if hw == [] or parts == [] do
      [s]
    else
      action = if s["action"] in ~w(heat_set screw), do: "place", else: s["action"]

      [%{s | "objects" => parts} |> Map.put("action", action)] ++
        Enum.map(hw, &hardware_step(s, &1, ctx))
    end
  end

  defp hardware_step(s, id, ctx) do
    hw = Context.hardware(ctx, id)

    s
    |> Map.delete("base")
    |> Map.merge(%{"objects" => [id], "action" => hardware_action(ctx, id), "path" => nil})
    |> then(fn step ->
      if hw.into,
        do:
          Map.merge(step, %{
            "direction" => hw.into,
            "distance_mm" => max((hw.length || 0) + 10, 20)
          }),
        else: step
    end)
  end

  defp hardware_action(ctx, id) do
    case Context.hardware(ctx, id).kind do
      "insert" -> "heat_set"
      k when k in @screws -> "screw"
      _ -> "place"
    end
  end

  ## Prepare

  defp prepare?(s, ctx), do: Enum.all?(s["objects"], &(prepare_kind(ctx, &1) != nil))

  defp prepare_kind(ctx, id) do
    case Context.hardware(ctx, id) do
      %{kind: kind} when kind in @prepare_kinds -> :insert
      %{kind: "magnet", captive: true} -> :captive
      %{kind: "magnet", glued: true} -> :glued
      _ -> nil
    end
  end

  defp prepare_steps(prep, ctx) do
    prep
    |> Enum.flat_map(fn s -> Enum.map(s["objects"], &{&1, s}) end)
    |> Enum.group_by(fn {id, _} -> {Context.hardware(ctx, id).part, prepare_kind(ctx, id)} end)
    |> Enum.sort_by(fn {_, [{_, s} | _]} -> s["n"] || 0 end)
    |> Enum.map(fn {{part, kind}, pairs} ->
      ids = Enum.map(pairs, &elem(&1, 0))
      count = ids |> Enum.map(&Context.hardware(ctx, &1).count) |> Enum.sum()

      joints =
        pairs
        |> Enum.flat_map(fn {_, s} -> s["joints"] || [] end)
        |> Enum.uniq()
        |> Enum.filter(&involves?(ctx.joints[&1], ids, ctx))

      part_name = Context.the(ctx, part)

      title =
        case kind do
          :insert -> "Press #{count} #{plural(count, "insert")} into #{part_name}"
          :captive -> "Put #{count} #{plural(count, "magnet")} into #{part_name} during its print"
          :glued -> "Glue #{count} #{plural(count, "magnet")} into #{part_name}"
        end

      %{
        "id" => step_id(ids),
        "kind" => "prepare",
        "title" => title,
        "action" =>
          case kind do
            :insert -> "heat_set"
            :captive -> "captive"
            :glued -> "glue"
          end,
        "objects" => ids,
        "part" => part,
        "moves" => Enum.map(pairs, fn {id, s} -> move(id, s) end),
        "hardware" => hardware_rows(ids, ctx),
        "joints" => joints,
        "tools" => tools(ids, Enum.map(pairs, &elem(&1, 1)), ctx),
        "notes" => notes(Enum.filter(joints, &(ctx.joints[&1]["type"] == "glue")), ids, ctx),
        "camera" => nil,
        "edited" => false
      }
    end)
  end

  ## Part steps and their hardware

  # Each sequence step becomes a draft; hardware that fastens the step before it
  # joins that step, and consecutive copies of the same item into the same part
  # join each other.
  defp merge(seq, ctx) do
    seq
    |> Enum.reduce([], fn s, acc ->
      case acc do
        [prev | before] ->
          cond do
            fastens?(s, prev, ctx) -> [absorb(prev, s, :fastener) | before]
            same_copies?(s, prev, ctx) -> [absorb(prev, s, :copies) | before]
            true -> [draft(s) | acc]
          end

        [] ->
          [draft(s)]
      end
    end)
    |> Enum.reverse()
  end

  defp draft(s),
    do: %{lead: s, seq: [s], fasteners: [], objects: s["objects"], kind: "assemble"}

  defp absorb(d, s, :fastener),
    do: %{
      d
      | seq: d.seq ++ [s],
        fasteners: d.fasteners ++ s["objects"],
        objects: d.objects ++ s["objects"]
    }

  defp absorb(d, s, :copies), do: %{d | seq: d.seq ++ [s], objects: d.objects ++ s["objects"]}

  defp hardware_only?(s, ctx), do: Enum.all?(s["objects"], &Context.hardware?(ctx, &1))

  defp fastens?(s, prev, ctx) do
    parts = Enum.reject(prev.objects, &Context.hardware?(ctx, &1))

    hardware_only?(s, ctx) and parts != [] and
      Enum.all?(s["objects"], fn id ->
        case owner(ctx, id) do
          nil ->
            hw = Context.hardware(ctx, id)
            hw.parent in parts or Enum.any?(Map.keys(hw.holes), &(&1 in parts))

          part ->
            part in parts
        end
      end)
  end

  # The part a piece of hardware holds: the `a` of a joint it is in.
  defp owner(ctx, id),
    do: Enum.find_value(Context.joints_of(ctx, id), &(&1["a"] != id && &1["a"]))

  defp same_copies?(s, prev, ctx) do
    hardware_only?(s, ctx) and prev.fasteners == [] and
      Enum.all?(prev.objects, &Context.hardware?(ctx, &1)) and
      MapSet.new(s["objects"] ++ prev.objects, &copy_key(ctx, &1)) |> MapSet.size() == 1
  end

  defp copy_key(ctx, id) do
    hw = Context.hardware(ctx, id)
    {hw.item_id, hw.length, target(ctx, id)}
  end

  defp finish(d, placed, ctx) do
    seq = d.seq
    lead = d.lead
    main = Enum.reject(lead["objects"], &Context.hardware?(ctx, &1))

    joints =
      seq
      |> Enum.flat_map(&(&1["joints"] || []))
      |> Enum.uniq()
      |> Enum.filter(&involves?(ctx.joints[&1], d.objects, ctx))

    title =
      cond do
        lead["base"] == true -> base_title(lead, ctx) <> fastening(d.fasteners, lead, ctx)
        main == [] -> hardware_title(d.objects, lead, placed, ctx)
        true -> part_title(main, lead, ctx) <> fastening(d.fasteners, lead, ctx)
      end

    %{
      "id" => step_id(d.objects),
      "kind" => if(lead["base"] == true, do: "base", else: d.kind),
      "title" => title,
      "action" => lead["action"] || "place",
      "objects" => d.objects,
      "moves" => moves(seq, d.fasteners, main),
      "hardware" => hardware_rows(d.objects, ctx),
      "targets" => targets(d.objects, ctx),
      "joints" => joints,
      "tools" => tools(d.objects, seq, ctx),
      "notes" =>
        [notes(joints, d.objects, ctx), force_note(lead)]
        |> Enum.reject(&(&1 in [nil, ""]))
        |> Enum.join(" "),
      "camera" => nil,
      "edited" => false
    }
  end

  # A joint belongs to a step when one of its pieces or its hardware is in it: a
  # magnet glued in during a Prepare step leaves its glue joint there.
  defp involves?(nil, _objects, _ctx), do: true

  defp involves?(j, objects, ctx) do
    if Context.hardware?(ctx, j["a"]) and j["a"] not in objects,
      do: false,
      else: Enum.any?([j["a"], j["b"] | j["hardware"] || []], &(&1 in objects))
  end

  # A part's fasteners come in after it, riding on it until it is seated.
  defp moves(seq, fasteners, main) do
    for s <- seq, id <- s["objects"] do
      if id in fasteners and main != [],
        do: id |> move(s) |> Map.merge(%{"stage" => 1, "with" => hd(main)}),
        else: move(id, s)
    end
  end

  defp move(id, s) do
    %{
      "object" => id,
      "direction" => s["direction"],
      "distance_mm" => s["distance_mm"] || 0,
      "then" => then_leg(s["then"]),
      "path" =>
        case s["path"] do
          %{"from_t" => t} = p -> %{"object" => p["object"] || id, "from_t" => t}
          _ -> nil
        end
    }
  end

  # The last leg of a two-leg move (docs/ASSEMBLY.md 3.5): in along `direction`,
  # then `then.distance_mm` along `then.direction` into the seat.
  defp then_leg(%{"direction" => [_, _, _] = d, "distance_mm" => mm}) when is_number(mm),
    do: %{"direction" => d, "distance_mm" => mm}

  defp then_leg(_), do: nil

  ## Titles

  defp base_title(s, ctx) do
    [id | _] = s["objects"]

    case ctx.ground do
      [g | _] -> "Start with #{Context.the(ctx, id)} on #{Context.the(ctx, g)}"
      [] -> "Set up #{Context.the(ctx, id)}"
    end
  end

  defp part_title([id | more], s, ctx) do
    x = Context.the(ctx, id) <> if(more == [], do: "", else: " and #{the_list(more, ctx)}")
    onto = target(ctx, id)
    on = if onto, do: Context.the(ctx, onto)
    side = side(s["direction"])
    above? = side == :above

    case s["action"] do
      "slide" when above? and on != nil ->
        "Slide #{x} down onto #{on}"

      "slide" ->
        "Slide #{x} in#{from(side)}"

      "snap" ->
        snap_title(x, s, on, side, ctx)

      "glue" when on != nil ->
        "Glue #{x} into #{on}"

      "glue" ->
        "Glue #{x} in place"

      "press" when on != nil ->
        "Press #{x} into #{on}" <> if(above?, do: "", else: from(side))

      "hinge" when on != nil ->
        "Fit #{x} on its hinge on #{on}"

      "thread" when on != nil ->
        "Screw #{x} onto #{on}"

      "drop" when on != nil ->
        "Set #{x} on #{on}"

      _ when on != nil ->
        "Place #{x} on #{on}" <> if(above? or side == nil, do: "", else: from(side))

      _ ->
        "Place #{x}" <> from(side)
    end
  end

  # A snap names what it clicks into or onto (the step's `to` and `into`), and a
  # connector that goes into its part before that part goes on is done in the hand
  # (the step's `bench`, docs/COMPLIANCE.md 5).
  defp snap_title(x, s, on, side, ctx) do
    to =
      case List.wrap(s["to"]) do
        [] -> on
        ids -> the_list(ids, ctx)
      end

    words =
      cond do
        to && s["into"] == true -> "Snap #{x} into #{to}"
        to -> "Snap #{x} onto #{to}"
        true -> "Snap #{x} on#{from(side)}"
      end

    if s["bench"], do: words <> ", in your hand", else: words
  end

  # How hard a snap step pushes, from the step's measured force.
  defp force_note(%{"action" => "snap", "force_n" => n}) when is_number(n) and n > 0 do
    kg = Float.round(n / 9.81, 1)

    "It takes a firm push, about #{round(n)} N (#{kg} kg), until you feel #{if n > 40, do: "each catch", else: "it"} click."
  end

  defp force_note(_), do: nil

  defp hardware_title(ids, s, placed, ctx) do
    [id | _] = ids
    hw = Context.hardware(ctx, id)
    what = counted(ids, ctx)
    into = target(ctx, id)
    into = if into, do: Context.the(ctx, into)
    side = from(side(s["direction"]))

    owner = owner(ctx, id)
    owner = if owner in placed, do: owner
    way = if side(s["direction"]) in [:above, :below, nil], do: "down", else: "on"

    case hw.kind do
      k when k in @screws and owner != nil ->
        "Screw #{Context.the(ctx, owner)} #{way} with #{what}"

      k when k in @screws and into != nil ->
        "Drive #{what} into #{into}#{side}"

      k when k in @screws ->
        "Drive in #{what}#{side}"

      "nut" ->
        "Fit #{what} on the screws"

      "washer" ->
        "Put #{what} on the screws"

      "spring" when into != nil ->
        "Drop #{what} into #{into}"

      "pin" when owner != nil ->
        if Enum.any?(Context.joints_of(ctx, id), &(&1["type"] == "hinge")),
          do: "Push #{what} through the hinge#{side}",
          else: "Push #{what} through #{Context.the(ctx, owner)}#{side}"

      _ when into != nil ->
        "Press #{what} into #{into}#{side}"

      _ ->
        "Fit #{what}#{side}"
    end
  end

  defp fastening([], _lead, _ctx), do: ""

  defp fastening([id | _] = ids, lead, ctx) do
    hw = Context.hardware(ctx, id)
    way = if side(lead["direction"]) in [:above, :below, nil], do: "down", else: "on"

    what =
      ids
      |> Enum.group_by(&{Context.hardware(ctx, &1).item_id, Context.hardware(ctx, &1).length})
      |> Enum.map(fn {_, same} -> counted(same, ctx) end)
      |> Enum.join(" and ")

    case hw.kind do
      k when k in @screws -> " and screw it #{way} with #{what}"
      "pin" -> " and pin it with #{what}"
      _ -> " and fix it with #{what}"
    end
  end

  # "4 × M3 x 12 screws": the copies of one item, counted.
  defp counted([id | _] = ids, ctx) do
    hw = Context.hardware(ctx, id)
    count = ids |> Enum.map(&Context.hardware(ctx, &1).count) |> Enum.sum()
    "#{count} × #{hw.short}#{noun(hw.kind, count)}"
  end

  defp noun(kind, count) when kind in @screws, do: " " <> plural(count, "screw")
  defp noun("pin", count), do: " " <> plural(count, "pin")
  defp noun(_kind, _count), do: ""

  # The part a hardware object or a part goes into: the `b` of its first joint as
  # `a`, else (hardware) the part that grips it, else its parent.
  defp target(ctx, id) do
    hw = Context.hardware(ctx, id)

    gripped =
      hw && Enum.find_value(hw.holes, fn {part, f} -> f in Context.gripping() && part end)

    case Enum.find(Context.joints_of(ctx, id), &(&1["a"] == id)) do
      %{"b" => b} -> b
      nil -> gripped || (hw && hw.part) || Context.parent(ctx, id)
    end
  end

  defp targets(ids, ctx) do
    ids |> Enum.map(&target(ctx, &1)) |> Enum.reject(&(is_nil(&1) or &1 in ids)) |> Enum.uniq()
  end

  defp side(nil), do: nil

  defp side([x, y, z]) do
    # The piece comes from the opposite side of the way it moves into place.
    {fx, fy, fz} = {-x, -y, -z}

    cond do
      abs(fz) >= abs(fx) and abs(fz) >= abs(fy) -> if fz > 0, do: :above, else: :below
      abs(fy) >= abs(fx) -> if fy < 0, do: :front, else: :back
      true -> if fx < 0, do: :left, else: :right
    end
  end

  defp side(_), do: nil

  defp from(nil), do: ""
  defp from(:above), do: " from above"
  defp from(:below), do: " from below"
  defp from(side), do: " from the #{side}"

  defp the_list(ids, ctx), do: ids |> Enum.map(&Context.the(ctx, &1)) |> Enum.join(" and ")

  ## Hardware, tools and notes

  defp hardware_rows(ids, ctx) do
    for id <- ids,
        hw = Context.hardware(ctx, id),
        do: %{
          "object" => id,
          "item" => hw.item_id,
          "length" => hw.length,
          "count" => hw.count,
          "label" => hw.label
        }
  end

  defp tools(ids, seq, ctx) do
    from_seq = for s <- seq, t = s["tool"], is_binary(t), do: t
    from_hw = for id <- ids, hw = Context.hardware(ctx, id), t = hw.tool, do: t
    distinct_tools(from_seq ++ from_hw)
  end

  defp upcase_first(<<c::utf8, rest::binary>>), do: String.upcase(<<c::utf8>>) <> rest
  defp upcase_first(s), do: s

  @doc """
  Tools without repeats, where a tool whose words are all in another one
  ("soldering iron with an insert tip" beside "Soldering iron with an M3
  insert tip") is the same tool.
  """
  @spec distinct_tools([String.t()]) :: [String.t()]
  def distinct_tools(tools) do
    words = fn t ->
      t |> String.downcase() |> String.split(~r/[^a-z0-9#.]+/, trim: true) |> MapSet.new()
    end

    tools = tools |> Enum.map(&upcase_first/1) |> Enum.uniq_by(&String.downcase/1)

    Enum.reject(tools, fn t ->
      Enum.any?(
        tools,
        &(&1 != t and MapSet.subset?(words.(t), words.(&1)) and words.(t) != words.(&1))
      )
    end)
  end

  defp notes(joint_ids, ids, ctx) do
    purposes =
      for j <- joint_ids, joint = ctx.joints[j], p = joint["purpose"], is_binary(p), do: p

    glue? = Enum.any?(joint_ids, &(ctx.joints[&1]["type"] == "glue"))

    install =
      ids
      |> Enum.map(&Context.hardware(ctx, &1))
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq_by(& &1.item_id)
      |> Enum.map(&install_note/1)

    glue =
      if glue?,
        do: [
          "Medium superglue: a thin film on one face, press and hold for 30 seconds. Full strength after a few hours."
        ],
        else: []

    (purposes ++ install ++ glue)
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.uniq()
    |> Enum.join(" ")
  end

  # The catalog's pin note is for a press fit; a pin turning in slip-fit holes slides in.
  defp install_note(%{kind: "pin", holes: holes} = hw) when map_size(holes) > 0 do
    if "press" in Map.values(holes),
      do: hw.notes,
      else: "Slide it through all the holes; the part on it should turn freely."
  end

  defp install_note(%{notes: n}) when is_binary(n) and n != "", do: n

  defp install_note(%{kind: "insert"}),
    do:
      "Heat the soldering iron to about 220 °C for PLA. Let each insert sink in under light pressure, stop when it is flush and square, and let it cool for a minute."

  defp install_note(%{kind: "magnet", captive: true, name: name}),
    do:
      "The printer pauses at the layer above the pockets. Drop each magnet in#{polarity(name)}, then resume the print to seal them in."

  defp install_note(%{kind: "magnet", name: name}),
    do: "Press each magnet into its pocket#{polarity(name)}. A drop of superglue keeps it there."

  defp install_note(%{kind: k, holes: holes}) when k in @screws do
    cond do
      Enum.any?(Map.values(holes), &(&1 in ~w(tap pilot thread))) ->
        "Turn each screw until it is snug, then stop: threads cut in PLA strip if you keep going."

      k == "wood_screw" ->
        "Drill a small pilot hole into the wood first so it doesn't split."

      true ->
        nil
    end
  end

  defp install_note(_), do: nil

  defp polarity(name) when is_binary(name) do
    case Regex.run(~r/\b([NS]) up\b/, name) do
      [_, pole] -> " with its #{pole} face up"
      _ -> ""
    end
  end

  defp polarity(_), do: ""

  ## Check steps

  # Checks come once everything is in: a hinge checked right after the lid goes on
  # swings before its pin is in (the pin step came later, in the hinged box).
  defp checks(steps, ctx) do
    moving =
      for step <- steps,
          id <- step["objects"],
          j <- Context.joints_of(ctx, id),
          j["a"] == id,
          j["type"] in @moving,
          Context.moves?(ctx, id),
          do: j

    steps ++ (moving |> Enum.uniq_by(& &1["id"]) |> Enum.map(&check_step(&1, ctx)))
  end

  defp check_step(j, ctx) do
    a = j["a"]
    retainer = retainer(j, ctx)

    title =
      case j["type"] do
        "slide" ->
          "Check: #{Context.the(ctx, a)} slides out and #{back(retainer, "slides back in")}"

        "hinge" ->
          "Check: #{Context.the(ctx, a)} swings open and #{back(retainer, "closes")}"

        "spring" ->
          "Check: #{Context.the(ctx, a)} springs back when you press it"
      end

    held = if is_map(retainer), do: retainer

    purposes =
      [j["purpose"], held && held["purpose"]]
      |> Enum.filter(&is_binary/1)
      |> Enum.uniq()

    %{
      "id" => "check_" <> j["id"],
      "kind" => "check",
      "title" => title,
      "action" => "check",
      "objects" => [a],
      "moves" => [],
      "motion" => %{"id" => a},
      "hardware" => [],
      "joints" => Enum.filter([j["id"], held && held["id"]], & &1),
      "tools" => [],
      "notes" => Enum.join(purposes, " "),
      "camera" => nil,
      "edited" => false
    }
  end

  defp retainer(%{"retained_by" => id}, ctx) when is_binary(id), do: ctx.joints[id] || id
  defp retainer(_j, _ctx), do: nil

  defp back(%{"type" => t}, _default) when t in ~w(detent snap), do: "clicks home"
  defp back(%{"type" => "magnet"}, _default), do: "snaps back onto its magnets"
  defp back("gravity", _default), do: "drops back into place"
  defp back("friction", _default), do: "stays wherever you leave it"
  defp back(_retainer, default), do: default

  ## Helpers

  @doc "A step's id: its objects, sorted and joined by `+`."
  @spec step_id([String.t()]) :: String.t()
  def step_id(ids), do: ids |> Enum.uniq() |> Enum.sort() |> Enum.join("+")

  defp plural(1, word), do: word
  defp plural(_, word), do: word <> "s"
end
