defmodule Clay.Plates do
  @moduledoc """
  Where each part prints: which plate of the printer and where on it
  (docs/ASSEMBLY.md 4.3, Print mode in DESIGN.md 7.13). `clay-py plates`
  lays them out with the planner the 3MF export uses, so what Print mode
  shows is what prints.

  Clay arranges the plates until the user moves a part. From then on the
  whole arrangement is theirs: it lives in `.clay/plates.json`, for the
  printer it was made on, the export keeps it, and parts added since go
  into free space. Arrange gives the plates back to Clay.

  A layout is `clay-py plates`' JSON (`printer_id`, the printer's bed,
  plates with each part's `at` and `turn_z`, and each part's footprint and
  the matrix that puts it on the bed in its print orientation), plus
  `printer` (id and title), `input_hash` and `custom`. Each printer's last
  one is cached in `.clay/out/plates/<printer>.json`.

  Every change to the arrangement is broadcast as `{:plates, :changed}` on
  the project's topic.
  """

  alias Clay.{Assembly, Chat, Cli, Export, Jobs, Project, Scene, Settings}
  alias Clay.Export.Spec

  @timeout to_timeout(minute: 10)

  @type layout :: map()

  @doc "The user's own arrangement, `.clay/plates.json`."
  @spec custom_path(Project.t()) :: Path.t()
  def custom_path(%Project{} = project), do: Project.path(project, "plates.json")

  defp cache_path(project, printer),
    do: Project.path(project, "out/plates/#{String.replace(printer, ~r/[^\w-]/u, "_")}.json")

  @doc """
  Lays out the plates for `printer` (an id, default the default printer)
  and caches the result. Options: `printer`, `on_progress` (`fn stage,
  fraction -> ... end`). `{:ok, layout}` or `{:error, message}`.
  """
  @spec run(Project.t(), keyword()) :: {:ok, layout()} | {:error, String.t()}
  def run(%Project{} = project, opts \\ []) do
    progress = opts[:on_progress] || fn _, _ -> :ok end
    progress.("rendering parts", 0.0)

    with :ok <- Clay.Hosted.local_only(),
         {:ok, printer} <- Export.printer(project, opts[:printer]),
         {:ok, _} <- render(project),
         # Hashed before anything is read, so an edit made meanwhile leaves this layout stale.
         hash = input_hash(project, printer["id"]),
         {:ok, scene} <- Scene.read(project),
         {:ok, parts} <- Spec.parts(scene),
         spec = Export.planner_spec(project, scene, parts, printer),
         {:ok, layout} <- plan(project, spec, progress) do
      layout
      |> Map.merge(%{
        "printer" => Map.take(printer, ~w(id title)),
        "custom" => spec["layout"] != nil,
        "input_hash" => hash
      })
      |> cache(project)
    end
  end

  defp plan(project, spec, progress) do
    dir = Project.path(project, "out/plates")
    File.mkdir_p!(dir)
    tag = System.unique_integer([:positive])
    spec_path = Path.join(dir, ".spec.#{tag}.json")
    out_path = Path.join(dir, ".layout.#{tag}.json")

    try do
      File.write!(spec_path, Jason.encode!(spec))

      with {:ok, _} <-
             Cli.py(["plates", "--spec", spec_path, "--out", out_path],
               timeout: @timeout,
               on_event: fn
                 %{"event" => "progress", "stage" => stage} = e -> progress.(stage, e["fraction"])
                 _ -> :ok
               end
             ),
           {:ok, body} <- File.read(out_path),
           {:ok, layout} <- Jason.decode(body) do
        {:ok, layout}
      else
        {:error, %Jason.DecodeError{}} -> {:error, "the plate layout came back unreadable"}
        {:error, reason} when is_atom(reason) -> {:error, "no plate layout: #{reason}"}
        error -> error
      end
    after
      File.rm(spec_path)
      File.rm(out_path)
    end
  end

  @doc "Runs `run/2` as a `Clay.Jobs` job of kind `plates`. Returns the job id."
  @spec start(Project.t(), keyword()) :: String.t()
  def start(%Project{} = project, opts \\ []) do
    Jobs.start(Project.key(project), "plates", fn update ->
      progress = fn stage, fraction -> update.(stage: stage, fraction: fraction) end

      case run(project, Keyword.put(opts, :on_progress, progress)) do
        {:ok, layout} -> {:ok, summary(layout)}
        error -> error
      end
    end)
  end

  @doc "`\"3 plates\"`."
  @spec summary(layout()) :: String.t()
  def summary(%{"plates" => [_]}), do: "1 plate"
  def summary(%{"plates" => plates}), do: "#{length(plates)} plates"

  @doc """
  The last layout for `printer` (an id, default the default printer), with
  `"stale"`: true when something it depends on changed since. Nil when
  there is none.
  """
  @spec last(Project.t(), String.t() | nil) :: layout() | nil
  def last(%Project{} = project, printer \\ nil) do
    id = printer || Settings.default_printer(project)

    with {:ok, body} <- File.read(cache_path(project, id)),
         {:ok, %{"input_hash" => hash, "printer_id" => ^id} = layout} <- Jason.decode(body) do
      Map.put(layout, "stale", hash != input_hash(project, id))
    else
      _ -> nil
    end
  end

  @doc "The last layout for `printer` while nothing it depends on changed, else nil."
  @spec cached(Project.t(), String.t() | nil) :: layout() | nil
  def cached(%Project{} = project, printer \\ nil) do
    case last(project, printer) do
      %{"stale" => false} = layout -> layout
      _ -> nil
    end
  end

  @doc """
  The layout's parts too big for the printer's bed: the planner's
  `bed_overflow` issues. Each such part prints anyway, centred on a plate of
  its own, so it can be scaled or cut in Bambu Studio.
  """
  @spec overflow(layout() | nil) :: [map()]
  def overflow(%{"issues" => issues}) when is_list(issues),
    do: Enum.filter(issues, &(&1["code"] == "bed_overflow"))

  def overflow(_layout), do: []

  @doc """
  What a dismissed overflow notice covers: the same parts with the same
  messages, which name their sizes and the printer, give the same key.
  """
  @spec overflow_key([map()]) :: non_neg_integer()
  def overflow_key(issues),
    do: issues |> Enum.map(&{&1["objects"], &1["message"]}) |> Enum.sort() |> :erlang.phash2()

  @doc "The overflow key the user last dismissed in Print, or nil."
  @spec dismissed(Project.t()) :: non_neg_integer() | nil
  def dismissed(%Project{} = project) do
    with {:ok, body} <- File.read(dismissed_path(project)),
         {:ok, %{"bed_overflow" => key}} when is_integer(key) <- Jason.decode(body) do
      key
    else
      _ -> nil
    end
  end

  @doc "Keeps the overflow notice for `key` hidden in this project until the key changes."
  @spec dismiss(Project.t(), non_neg_integer()) :: :ok
  def dismiss(%Project{} = project, key) when is_integer(key),
    do: write!(dismissed_path(project), Jason.encode!(%{"bed_overflow" => key}))

  defp dismissed_path(project), do: Project.path(project, "dismissed.json")

  @doc """
  The user's arrangement for `printer` as the planner takes it
  (`%{"plates" => [%{"objects" => [%{"id", "at", "turn_z"}]}]}`), or nil
  when Clay arranges, or the arrangement was made for another printer or
  isn't one.
  """
  @spec custom(Project.t(), String.t()) :: map() | nil
  def custom(%Project{} = project, printer) do
    with {:ok, body} <- File.read(custom_path(project)),
         {:ok, %{"printer" => ^printer, "plates" => plates}} when is_list(plates) <-
           Jason.decode(body),
         {:ok, plates} <- entries(Enum.map(plates, &objects/1)) do
      %{"plates" => plates}
    else
      _ -> nil
    end
  end

  defp objects(%{"objects" => objects}), do: objects
  defp objects(_), do: nil

  @doc """
  Moves part `id` to plate `n` (1-based; one past the last opens a new
  plate) at `at` turned `turn_z` degrees, and keeps the whole layout as the
  user's. A plate left empty goes. `{:ok, layout}`, `{:error, :stale}` when
  what the layout depends on changed since it was laid out, or `{:error,
  message}`. The browser checked the spot; the next layout run checks it
  again and moves the part, saying why, if it doesn't fit.
  """
  @spec place(Project.t(), layout(), String.t(), pos_integer(), [number()], number()) ::
          {:ok, layout()} | {:error, :stale | String.t()}
  def place(%Project{} = project, %{"plates" => plates} = layout, id, n, [x, y], turn_z)
      when is_integer(n) and n >= 1 and is_number(x) and is_number(y) and is_number(turn_z) do
    cond do
      layout["input_hash"] != input_hash(project, layout["printer_id"]) ->
        {:error, :stale}

      not Map.has_key?(layout["parts"] || %{}, id) ->
        {:error, "#{id} isn't a printed part"}

      n > length(plates) + 1 ->
        {:error, "there is no plate #{n}"}

      true ->
        from = plate_of(layout, id)
        entry = %{"id" => id, "at" => [round2(x), round2(y)], "turn_z" => normal_turn(turn_z)}
        without = Enum.map(plates, &Map.update!(&1, "objects", fn o -> drop(o, id) end))

        plates =
          if n <= length(without) do
            List.update_at(without, n - 1, &Map.update!(&1, "objects", fn o -> o ++ [entry] end))
          else
            without ++ [%{"kind" => "packed", "objects" => [entry]}]
          end

        plates
        |> Enum.with_index(1)
        |> Enum.reject(fn {plate, _} -> plate["objects"] == [] end)
        |> Enum.with_index(1)
        |> Enum.map(fn {{plate, was}, now} ->
          plate = Map.update!(plate, "objects", &mark_custom/1)
          # A move within one plate keeps its parts, so its name and fill hold.
          if from != n and was in [from, n],
            do: refresh(plate, now, layout),
            else: Map.put(plate, "n", now)
        end)
        |> then(&keep(project, layout, &1))
    end
  end

  def place(_project, _layout, _id, _n, _at, _turn), do: {:error, "that isn't a place on a plate"}

  @doc """
  Whether plate `n` prints more than one colour but has no prime tower yet,
  as after a drop brought it a second colour: the planner must lay it out
  again to place one.
  """
  @spec needs_tower?(layout(), pos_integer()) :: boolean()
  def needs_tower?(%{"plates" => plates, "parts" => parts}, n) do
    case Enum.find(plates, &(&1["n"] == n)) do
      %{"objects" => objects} = plate ->
        colours =
          for %{"id" => id} <- objects,
              part = parts[id] || %{},
              colour <- [part["color"] | part["paint"] || []],
              is_binary(colour),
              uniq: true,
              do: String.downcase(colour)

        is_nil(plate["tower"]) and length(colours) > 1

      nil ->
        false
    end
  end

  @doc """
  Sets the user's arrangement for `printer` from plates in order, each a
  non-empty list of `%{"id", "at" => [x, y], "turn_z"}` (the `export_print`
  tool's `plates`), naming each printed part at most once. It replaces the
  arrangement; parts it leaves out are packed into free space. The planner
  checks every spot on the next layout or export.
  """
  @spec put_custom(Project.t(), String.t(), list()) :: :ok | {:error, String.t()}
  def put_custom(%Project{} = project, printer, plates) do
    with {:ok, plates} <- entries(plates),
         :ok <- known_parts(project, plates) do
      put_arrangement(project, printer, plates)
    else
      :error -> {:error, "plates is a list of plates, each a list of {id, at: [x, y], turn_z}"}
      error -> error
    end
  end

  # An arrangement's plates as the planner takes them, or :error for any other shape.
  defp entries([_ | _] = plates) do
    plates =
      Enum.map(plates, fn
        [_ | _] = objects -> Enum.map(objects, &entry/1)
        _ -> [:error]
      end)

    if Enum.any?(plates, &(:error in &1)),
      do: :error,
      else: {:ok, Enum.map(plates, &%{"objects" => &1})}
  end

  defp entries(_), do: :error

  defp entry(%{"id" => id, "at" => [x, y]} = object)
       when is_binary(id) and is_number(x) and is_number(y) do
    case object["turn_z"] do
      turn when is_number(turn) or is_nil(turn) ->
        %{"id" => id, "at" => [round2(x), round2(y)], "turn_z" => normal_turn(turn || 0)}

      _ ->
        :error
    end
  end

  defp entry(_), do: :error

  defp known_parts(project, plates) do
    ids = for %{"objects" => objects} <- plates, %{"id" => id} <- objects, do: id

    printed =
      case Spec.parts(Scene.load(project)) do
        {:ok, parts} -> Enum.flat_map(parts, &Spec.copy_ids/1)
        {:error, _} -> []
      end

    cond do
      (unknown = ids |> Enum.reject(&(&1 in printed)) |> Enum.uniq()) != [] ->
        {:error, "#{Enum.join(unknown, ", ")}: not printed parts of this project"}

      (twice = Enum.uniq(ids -- Enum.uniq(ids))) != [] ->
        {:error, "#{Enum.join(twice, ", ")}: on more than one plate"}

      true ->
        :ok
    end
  end

  @doc "The number of the plate part `id` is on, or 1."
  @spec plate_of(layout(), String.t()) :: pos_integer()
  def plate_of(%{"plates" => plates}, id) do
    Enum.find_value(plates, 1, fn p -> Enum.any?(p["objects"], &(&1["id"] == id)) && p["n"] end)
  end

  @doc """
  Hands `printer`'s plates back to Clay: forgets the user's arrangement
  when it was made for that printer. Returns what it was (nil if there was
  none), so Undo can put it back.
  """
  @spec reset(Project.t(), String.t()) :: binary() | nil
  def reset(%Project{} = project, printer) do
    path = custom_path(project)

    with {:ok, body} <- File.read(path),
         {:ok, %{"printer" => ^printer}} <- Jason.decode(body),
         :ok <- File.rm(path) do
      changed(project)
      body
    else
      _ -> nil
    end
  end

  @doc "Puts back an arrangement `reset/2` returned."
  @spec restore(Project.t(), binary() | nil) :: :ok
  def restore(%Project{} = _project, nil), do: :ok

  def restore(%Project{} = project, body) when is_binary(body) do
    write!(custom_path(project), body)
    changed(project)
  end

  @doc """
  What a layout depends on: everything an export does (`Clay.Export.input_hash/3`,
  which counts the user's arrangement too). Same hash, same plates.
  """
  @spec input_hash(Project.t(), String.t()) :: String.t()
  def input_hash(%Project{} = project, printer), do: Export.input_hash(project, nil, printer)

  @doc "Where the orientation cache lives, shared with the export."
  @spec cache_dir(Project.t()) :: Path.t()
  def cache_dir(%Project{} = project), do: Project.path(project, "out/cache")

  @doc "A printer's bed from the catalog, as the viewer draws it before the planner reads its profile."
  @spec bed(map()) :: map()
  def bed(%{"bed" => [x, y, z]} = printer) do
    [ux, uy | _] = printer["usable"] || [x - 12, y - 12]
    mx = (x - ux) / 2
    my = (y - uy) / 2
    %{"size" => [x, y], "height" => z, "usable" => [mx, my, x - mx, y - my], "exclude" => []}
  end

  # Writes the arrangement as the user's, then the layout with its new hash.
  defp keep(project, layout, plates) do
    printer = layout["printer_id"]

    arrangement =
      for p <- plates, do: %{"objects" => Enum.map(p["objects"], &Map.take(&1, ~w(id at turn_z)))}

    :ok = put_arrangement(project, printer, arrangement)

    layout
    |> Map.merge(%{
      "plates" => plates,
      "custom" => true,
      "input_hash" => input_hash(project, printer)
    })
    |> cache(project)
  end

  defp put_arrangement(project, printer, plates) do
    if custom(project, printer) == %{"plates" => plates} do
      :ok
    else
      write!(
        custom_path(project),
        Jason.encode_to_iodata!(%{"printer" => printer, "plates" => plates}, pretty: true)
      )

      changed(project)
    end
  end

  defp changed(project) do
    :ok = Clay.Export.PrintJob.invalidate(project)
    _ = Chat.broadcast(Project.key(project), {:plates, :changed})
    :ok
  end

  # A plate whose parts changed: its number, name and fill, and nothing moved.
  defp refresh(plate, n, layout) do
    parts = layout["parts"]
    ids = Enum.map(plate["objects"], & &1["id"])
    [x0, y0, x1, y1] = get_in(layout, ["bed", "usable"])
    area = Enum.sum(Enum.map(ids, &footprint_area(parts[&1]["footprint"])))
    names = Enum.map(ids, &(parts[&1]["name"] || &1))

    Map.merge(plate, %{
      "n" => n,
      "name" =>
        if(length(names) <= 3, do: Enum.join(names, ", "), else: "#{length(names)} parts"),
      "fill" => Float.round(area / max((x1 - x0) * (y1 - y0), 1), 3),
      "moved" => []
    })
  end

  defp footprint_area(polygons) when is_list(polygons) do
    polygons
    |> Enum.map(fn p ->
      ring_area(p["outer"]) - Enum.sum(Enum.map(p["holes"] || [], &ring_area/1))
    end)
    |> Enum.sum()
  end

  defp footprint_area(_), do: 0

  # The shoelace formula.
  defp ring_area([_, _, _ | _] = ring) do
    ring
    |> Enum.zip(tl(ring) ++ [hd(ring)])
    |> Enum.map(fn {[x0, y0], [x1, y1]} -> x0 * y1 - x1 * y0 end)
    |> Enum.sum()
    |> abs()
    |> Kernel./(2)
  end

  defp ring_area(_), do: 0

  defp drop(objects, id), do: Enum.reject(objects, &(&1["id"] == id))
  defp mark_custom(objects), do: Enum.map(objects, &Map.put(&1, "custom", true))

  defp normal_turn(turn) do
    t = turn |> Kernel.*(1.0) |> Float.round(2)
    t = t - 360 * Float.floor(t / 360)
    if t >= 360, do: 0.0, else: t
  end

  defp round2(v), do: Float.round(v * 1.0, 2)

  defp cache(layout, project) do
    write!(cache_path(project, layout["printer_id"]), Jason.encode_to_iodata!(layout))
    {:ok, layout}
  end

  # Whole or not at all: a reader never sees half a file.
  defp write!(path, body) do
    File.mkdir_p!(Path.dirname(path))
    tmp = "#{path}.#{System.unique_integer([:positive])}.tmp"
    File.write!(tmp, body)
    File.rename!(tmp, path)
  end

  defp render(project) do
    case Assembly.render(project, views: false) do
      {:ok, result} ->
        {:ok, result}

      {:error, errors} ->
        {:error,
         "the parts don't render, so there are no plates to lay out:\n" <>
           Enum.map_join(errors, "\n", fn {id, log} -> "#{id}: #{log}" end)}
    end
  end
end
