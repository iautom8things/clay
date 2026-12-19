defmodule Clay.Assembly do
  @moduledoc """
  Turns a project's scene into geometry: one STL per object in its own frame,
  the negatives that parts carve with `clay_negative`, the manifest viewers
  load, fit checks, and look images. docs/SCENES.md is the contract.

  A render goes:

    1. Load the scene, make sure `.clay/clay.scad` exists, prepare each source.
    2. Anchors pass: evaluate the sources that use the library, without
       building geometry, for their `clay_anchor` and `clay_uses` echoes.
       `clay_box` gives each part the boxes of its last render here.
    3. Render in waves: objects that others use (fixtures, mostly) first.
       Before a part renders, the negatives it uses are computed. A part with
       volumes renders after them, and its carves are cut into it
       (`Clay.Assembly.Compose`). Each wave runs 4 renders at a time. When a
       part's boxes changed and its anchors come from them, evaluate it again
       and render once more, up to 3 times.
    4. Write the manifest and `model.stl`, broadcast, and draw `views.png`.

  Everything is cached per object in `.clay/out/objects/`, keyed by what the
  output depends on, so a slider change on one part re-renders that part
  alone. A negative is cached by the fixture's STL, its motion relative to
  its seated pose, and its clearance. It's stored in the fixture's seated
  frame and placed with a matrix, so moving a fixture or its anchor doesn't
  recompute it.

  Renders of one project run one at a time.
  """

  require Logger

  alias Clay.{Chat, Cli, Project, Scad, ScadLib, Scene, Settings, Workpad}
  alias Clay.Assembly.{Compose, Echo, Look, Sources, Stl}
  alias Clay.Scene.{Math, Object, Volume}

  @samples 24
  @concurrency 4
  @timeout to_timeout(minute: 10)
  @empty_rows %{
    negatives: [],
    fixtures: [],
    objects: [],
    boxes: [],
    holes: [],
    fit: [],
    laser: []
  }
  @unsettled "its anchors depend on clay_box of objects pinned to them, so they move on every render"
  @settle_rounds 3
  # The .clay/out folders renders and checks write into by name and prune.
  @render_dirs ~w(objects gen negative adopt fit looks printability laser mechanics)
  @linked "A folder Clay writes to under .clay is a symlink, so nothing changed. Render files must stay inside the project."

  ## Render

  @doc """
  Renders the scene. Options:

    * `views`: also draw `views.png` with `look/2` (default `true`)
    * `broadcast`: send render progress and the manifest to viewers (default `true`)
    * `announce`: signal the start to the viewer (default `true`). Input checks
      already have a job indicator and still publish changes and the final scene.

  Returns `{:ok, %{manifest:, objects: %{id => %{stl, bbox, stats, echo, warnings}}, anchors:, views:}}`
  or `{:error, %{id => log}}`. The manifest is written and broadcast either
  way; objects that fail keep their last good STL and get an `"error"`.
  """
  def render(%Project{} = project, opts \\ []) do
    locked(project, fn ->
      cond do
        not inside?(project) ->
          {:error, %{"scene" => @linked}}

        not live_draft?(project) ->
          {:error, %{"scene" => "This draft was discarded. Choose Main or an open draft."}}

        true ->
          do_render(project, opts)
      end
    end)
  end

  defp live_draft?(%Project{area: nil}), do: true

  # Read after inside?/1, so the folders on the way are real. A scratch copy of
  # a draft links its draft.json, which only gets read.
  defp live_draft?(%Project{area: %{id: id}} = project) do
    with {:ok, bytes} <- File.read(Project.path(project, "draft.json")),
         {:ok, %{"id" => ^id}} <- Jason.decode(bytes),
         do: true,
         else: (_ -> false)
  end

  @doc """
  Whether any process, the caller included, holds the project's render lock
  right now. It probes with a requester of its own, so it never releases a
  lock the caller holds.
  """
  def busy?(%Project{} = project) do
    probe = {{__MODULE__, project.dir}, make_ref()}
    free? = :global.set_lock(probe, [node()], 0)
    if free?, do: :global.del_lock(probe, [node()])
    not free?
  end

  # Clay renders outside the agent's sandbox. A link where a render writes or
  # prunes, such as .clay/out, or .clay/drafts swapped for one while a draft's
  # render waited for its lock, would carry both out of the project. Callers
  # check right before the work, after any wait for the lock. A swap during
  # the work stays possible.
  defp inside?(project) do
    Enum.all?(@render_dirs, fn dir ->
      case own_path(project, ".clay/out/" <> dir) do
        {:ok, path} -> no_links?(path)
        :error -> false
      end
    end)
  end

  @doc """
  `:ok` when no folder renders and checks write or prune under .clay/out is a symlink or
  holds one, and no folder on the way there from the outermost project is one. Otherwise
  an error saying render files must stay inside the project. Check after any wait for the
  render lock.
  """
  def inside(%Project{} = project), do: if(inside?(project), do: :ok, else: {:error, @linked})

  @doc "The same check for `folder`, an absolute path Clay writes into: it and the way to it."
  def inside(%Project{} = project, folder) do
    case own_path(project, folder) do
      {:ok, _} -> :ok
      :error -> {:error, @linked}
    end
  end

  # Resolved from the outermost project, so a link at its .clay/drafts or
  # .clay/proposals counts for a draft or a contender inside it. `path` is
  # absolute or relative to the project.
  defp own_path(%Project{dir: dir}, path) do
    [root | _] = String.split(Path.expand(dir), "/.clay/", parts: 2)
    Clay.SafePath.resolve(root, Path.expand(path, dir))
  end

  defp no_links?(dir) do
    case File.ls(dir) do
      {:ok, names} ->
        Enum.all?(names, fn name ->
          path = Path.join(dir, name)

          case File.lstat(path, [:raw]) do
            {:ok, %{type: :symlink}} -> false
            {:ok, %{type: :directory}} -> no_links?(path)
            _ -> true
          end
        end)

      {:error, _} ->
        true
    end
  end

  @doc "Runs while no render or draft discard can change this project's render files."
  def while_idle(%Project{} = project, fun) when is_function(fun, 0), do: locked(project, fun)

  @doc """
  Waits at most timeout milliseconds for the render lock. The work under it has no deadline
  of its own. Each OpenSCAD and clay-py run in it stops at its own.
  """
  def while_idle(%Project{} = project, fun, timeout) when is_function(fun, 0) do
    deadline = System.monotonic_time(:millisecond) + timeout
    locked(project, fun, deadline)
  end

  @doc """
  Fast-path transform sync for `.clay/out/scene.json` after moving, aligning,
  distributing, or snapping standalone objects. Recomputes world matrices and
  motion frames from `.clay/scene.json` and broadcasts `{:viewer, :scene, manifest}`
  without invoking OpenSCAD or `clay-py`.

  Returns `:needs_render` when a full render is required (e.g. missing manifest,
  moved volume, or another part's SCAD code references a moved object).
  """
  @spec sync_transforms(Project.t(), [String.t()], keyword()) ::
          {:ok, map()} | :needs_render
  def sync_transforms(%Project{} = project, moved_ids, opts \\ []) when is_list(moved_ids) do
    if Clay.Hosted.enabled?() or busy?(project) do
      :needs_render
    else
      locked(project, fn ->
        with true <- inside?(project),
             true <- live_draft?(project),
             %{"objects" => rows} = current when is_list(rows) <- manifest(project),
             true <- current["rendering"] != true,
             {:ok, scene} <- Scene.read(project),
             true <- fast_transform_safe?(project, scene, rows, moved_ids) do
          anchors = Scene.cached_anchors(project)
          by_id = Map.new(scene.objects, &{&1.id, &1})

          updated_rows =
            for row <- rows, %Object{} = o <- [by_id[row["id"]]] do
              row
              |> Map.put("matrix", round_matrix(Scene.world_matrix(scene, o.id, anchors, 0)))
              |> Map.drop(["times", "frames"])
              |> Map.merge(motion_frames(scene, o.id, anchors))
            end

          affected = affected_ids(scene, moved_ids)

          collisions =
            for c <- current["collisions"] || [],
                not Enum.any?(String.split(c["id"] || "", "__"), &MapSet.member?(affected, &1)),
                do: c

          updated =
            current
            |> Map.put("version", System.system_time(:microsecond))
            |> Map.put("objects", updated_rows)
            |> Map.put("collisions", collisions)

          write_manifest(project, updated)

          if opts[:broadcast] != false do
            Chat.broadcast(Project.key(project), {:viewer, :scene, updated})
          end

          {:ok, updated}
        else
          _ -> :needs_render
        end
      end)
    end
  end

  defp fast_transform_safe?(project, scene, rows, moved_ids) do
    row_ids = MapSet.new(rows, & &1["id"])
    scene_ids = MapSet.new(scene.objects, & &1.id)
    affected = affected_ids(scene, moved_ids)

    same_set? = MapSet.equal?(row_ids, scene_ids)

    moved_ok? =
      Enum.all?(moved_ids, fn id ->
        case Scene.get(scene, id) do
          %Object{role: role} when role in ~w(part fixture context) -> true
          _ -> false
        end
      end)

    no_cross_boundary_uses? =
      Enum.all?(scene.objects, fn o ->
        in_moved? = MapSet.member?(affected, o.id)

        uses(project, o.id)
        |> Enum.all?(fn {_kind, target} ->
          cond do
            target == "*" -> not in_moved?
            in_moved? -> MapSet.member?(affected, target)
            true -> not MapSet.member?(affected, target)
          end
        end)
      end)

    same_set? and moved_ok? and no_cross_boundary_uses?
  end

  defp affected_ids(scene, moved_ids) do
    seed = MapSet.new(moved_ids)
    expand_descendants(scene.objects, seed)
  end

  defp expand_descendants(objects, acc) do
    next =
      Enum.reduce(objects, acc, fn o, set ->
        if is_binary(o.parent) and MapSet.member?(set, o.parent),
          do: MapSet.put(set, o.id),
          else: set
      end)

    if MapSet.size(next) == MapSet.size(acc), do: next, else: expand_descendants(objects, next)
  end

  @doc "The object references recorded by the last anchors evaluation."
  def uses(%Project{} = project, id) do
    case read_json(object_path(project, id, "eval.json")) do
      %{"uses" => rows} when is_list(rows) ->
        for [kind, target] <- rows, is_binary(kind) and is_binary(target), do: {kind, target}

      _ ->
        []
    end
  end

  # An empty scene renders too: its empty manifest clears the viewer.
  defp do_render(project, opts) do
    opts =
      Keyword.put(
        opts,
        :studio,
        if(opts[:broadcast] != false, do: Workpad.studio_render(project))
      )

    case Scene.read(project) do
      {:ok, scene} ->
        build(project, scene, opts)

      {:error, msg} ->
        start_render(project, opts, manifest(project))
        Workpad.studio_emit(opts[:studio], :render_failed, [], %{error: msg})
        if opts[:broadcast] != false, do: broadcast_render_error(project, msg)
        {:error, %{"scene" => msg}}
    end
  after
    Clay.SafePath.rm_rf(Project.path(project, "out/adopt"))
  end

  defp start_render(project, opts, previous) do
    # The reel writer must see the version on disk after pinning the old parts.
    Workpad.studio_emit(opts[:studio], :render_started, [], %{version: previous["version"]})
    if opts[:broadcast] != false and opts[:announce] != false, do: broadcast_rendering(project)
  end

  defp build(project, scene, opts) do
    streaming? = opts[:broadcast] != false and not Clay.Hosted.enabled?()
    previous = snapshot_previous(project, scene, streaming?)
    start_render(project, opts, previous)
    ScadLib.ensure(project)

    jobs =
      Map.new(
        scene.objects,
        &{&1.id, Sources.prepare(project, &1, Volume.gap(project, scene, &1))}
      )

    evals = evaluate(project, jobs, &last_boxes(project, &1))

    ctx =
      context(project, scene, jobs, evals)
      |> Map.merge(%{
        studio: opts[:studio],
        streaming: streaming?,
        held: held(scene, evals),
        previous: Map.new(previous["objects"] || [], &{&1["id"], &1})
      })

    results = waves(ctx)
    {ctx, evals, results} = settle(ctx, evals, results)
    finish(ctx, evals, results, opts)
  end

  defp context(project, scene, jobs, evals) do
    %{
      project: project,
      scene: scene,
      jobs: jobs,
      anchors:
        project |> anchors(evals) |> mesh_anchors(project, scene) |> inherit_anchors(scene),
      uses: Map.new(scene.objects, &{&1.id, uses(evals[&1.id])}),
      slips: slips(project, scene),
      volumes: volumes(scene),
      zones: zones(scene)
    }
  end

  # The geometry volumes (`carve`, `add`) on each object they change, in scene
  # order. They stay out of `uses`, which goes into the body's key: a part's
  # geometry volumes change only its final key (Compose). Zone volumes never
  # enter compose or change a part's STL.
  defp volumes(scene) do
    scene.objects
    |> Enum.filter(&Volume.geometry?/1)
    |> Enum.group_by(& &1.parent, & &1.id)
  end

  # The print/support zone volumes (`settings`, `supports`, `no_supports`) on
  # each printed part, for cached coverage checks (`Compose.measure_zones/3`).
  defp zones(scene) do
    scene.objects
    |> Enum.filter(&Volume.zone?/1)
    |> Enum.group_by(& &1.parent, & &1.id)
  end

  # The measured slip fit of each material a part prints in, read once a render.
  defp slips(project, scene) do
    for o <- scene.objects, uniq: true do
      material = material(scene, o)
      {material, Settings.fit(project, nil, material)["slip"]}
    end
    |> Map.new()
  end

  defp material(scene, o), do: (Map.get(Scene.owner(scene, o), :print) || %{})["material"]

  defp uses({:ok, eval}), do: eval.uses
  defp uses(_), do: []

  # The anchors pass knows clay_box values only from each part's last render.
  # When this render's boxes differ, the parts that read them are evaluated
  # again, and when that moves their anchors (a shadow board's hook follows
  # its plate), everything renders once more, mostly from cache, so what's
  # pinned there follows. That repeats: a hung shadow board deepens its
  # pockets from its tools' thickness, which moves the tools, whose boxes then
  # move but keep their size, so it settles in a second round. A part whose
  # boxes still move after @settle_rounds measures what's pinned to its own
  # box-made anchors, which can't settle.
  #
  # A part whose carving failed still rendered its body, so its boxes are the
  # body's: a volume pinned to an anchor made from them settles too.
  defp settle(ctx, evals, results, round \\ 1) do
    case boxes_changed(ctx, results, evals) do
      changed when changed == %{} ->
        {ctx, evals, results}

      changed ->
        jobs = Map.take(ctx.jobs, Map.keys(changed))
        evals = Map.merge(evals, evaluate(ctx.project, jobs, &changed[&1]))

        again =
          Map.merge(ctx, context(ctx.project, ctx.scene, ctx.jobs, evals))
          |> Map.put(:streaming, false)

        if again.anchors == ctx.anchors and again.uses == ctx.uses do
          {ctx, evals, results}
        else
          results = again |> waves() |> with_changes(results)

          if round < @settle_rounds do
            settle(again, evals, results, round + 1)
          else
            {again, unsettled(again, evals, results, changed), results}
          end
        end
    end
  end

  defp unsettled(ctx, evals, results, changed) do
    for {id, _boxes} <- boxes_changed(ctx, results, evals),
        Map.has_key?(changed, id),
        reduce: evals do
      evals ->
        Map.update!(evals, id, fn {:ok, eval} ->
          {:ok, Map.update!(eval, :problems, &(&1 ++ [@unsettled]))}
        end)
    end
  end

  defp boxes_changed(ctx, results, evals) do
    for {id, result} <- results,
        {:ok, eval} <- [evals[id]],
        boxes = result_boxes(ctx, id, result),
        boxes != nil and boxes != eval.boxes,
        into: %{},
        do: {id, boxes}
  end

  defp result_boxes(_ctx, _id, {:ok, info}), do: info.rows.boxes

  defp result_boxes(ctx, id, {:error, _}),
    do: get_in(read_json(object_path(ctx.project, id, "body.json")) || %{}, ["rows", "boxes"])

  # What changed in a part's carves in an earlier round is still news when
  # the next round composes it again from cache.
  defp with_changes(results, earlier) do
    Map.new(results, fn
      {id, {:ok, %{changed: now} = info}} ->
        case earlier[id] do
          {:ok, %{changed: [_ | _] = before}} -> {id, {:ok, %{info | changed: before ++ now}}}
          _ -> {id, {:ok, info}}
        end

      other ->
        other
    end)
  end

  ## Anchors pass

  defp evaluate(project, jobs, boxes) do
    jobs
    |> Enum.filter(fn {_id, job} -> match?({:ok, %{kind: :scad, clay?: true}}, job) end)
    |> async(fn {id, {:ok, job}} -> evaluate(project, id, job, boxes.(id)) end)
    |> Map.new(fn {{id, _job}, result} -> {id, result} end)
  end

  # `boxes` are the clay_box rows the evaluation sees, so they are in its key.
  defp evaluate(project, id, job, boxes) do
    key = hash({:eval, job.inputs, boxes})
    sidecar = object_path(project, id, "eval.json")

    case read_json(sidecar) do
      %{"key" => ^key, "anchors" => anchors, "uses" => uses, "problems" => problems} ->
        {:ok,
         %{
           anchors: anchors,
           uses: Enum.map(uses, &List.to_tuple/1),
           problems: problems,
           boxes: boxes
         }}

      _ ->
        defines = Map.merge(job.defines, ScadLib.boxes_define(boxes))

        with {:ok, lines} <- Scad.echo_file(job.file, defines: defines, cd: project.dir) do
          eval = Echo.parse(lines)
          uses = Enum.map(eval.uses, &Tuple.to_list/1)

          write_json(sidecar, %{
            "key" => key,
            "anchors" => eval.anchors,
            "uses" => uses,
            "problems" => eval.problems
          })

          {:ok, eval |> Map.take([:anchors, :uses, :problems]) |> Map.put(:boxes, boxes)}
        end
    end
  end

  # A carved part's final sidecar keeps its body's rows, so the first volume
  # leaves its eval key as it was.
  defp last_boxes(project, id) do
    meta =
      read_json(object_path(project, id, "json")) ||
        read_json(object_path(project, id, "body.json")) || %{}

    get_in(meta, ["rows", "boxes"]) || []
  end

  # A source that fails to evaluate keeps its last anchors, so what's pinned to it stays put.
  defp anchors(project, evals) do
    previous = Scene.cached_anchors(project)

    Map.new(evals, fn
      {id, {:ok, eval}} -> {id, eval.anchors}
      {id, {:error, _}} -> {id, Map.get(previous, id, %{})}
    end)
  end

  # An object a plugin made is a mesh in its source's frame, so it publishes
  # the anchors of the nearest source that has any (docs/PLUGINS.md 4.5.2):
  # what is pinned to it, glob anchors and mates keep working.
  defp inherit_anchors(anchors, scene) do
    for %Object{derived: %{}} = o <- scene.objects, reduce: anchors do
      acc ->
        case Enum.find(Scene.sources_of(scene, o.id), &Map.has_key?(anchors, &1.id)) do
          nil -> acc
          src -> Map.put(acc, o.id, anchors[src.id])
        end
    end
  end

  defp mesh_anchors(anchors, project, scene) do
    for %Object{id: id, source: %{"type" => "mesh", "file" => file}} <- scene.objects,
        reduce: anchors do
      acc ->
        sidecar = Path.rootname(Path.expand(file, project.dir)) <> ".anchors.json"

        case read_json(sidecar) do
          %{} = published ->
            valid =
              Map.filter(published, fn {_name, matrix} ->
                is_list(matrix) and length(matrix) == 16 and Enum.all?(matrix, &is_number/1)
              end)

            Map.update(acc, id, valid, &Map.merge(&1, valid))

          _ ->
            acc
        end
    end
  end

  ## Waves

  # A legacy page may still name the mutable STL. Pin its bytes before any new
  # task can replace them, so pending/failed rows and reloads keep the old pose.
  defp snapshot_previous(project, scene, streaming?) do
    case manifest(project) do
      %{"objects" => rows} = previous ->
        rows =
          Enum.map(rows, fn row ->
            with false <- Clay.Hosted.enabled?(),
                 nil <- row["h"],
                 %Object{} <- Scene.get(scene, row["id"]),
                 url when is_binary(url) <- row["url"],
                 true <- Regex.match?(~r/\.stl(?:\?|$)/, url),
                 %{} = meta <- read_json(object_path(project, row["id"], "json")),
                 true <- File.regular?(object_path(project, row["id"], "stl")) do
              meta = publish_stl(project, row["id"], meta)

              row
              |> Map.put("h", meta["h"])
              |> Map.put("url", Regex.replace(~r/\.stl(?=\?|$)/, url, ".#{meta["h"]}.stl"))
            else
              _ -> row
            end
          end)

        upgraded = Map.put(previous, "objects", rows)

        # A page can close before any changed part lands. Mark the last picture
        # unfinished on disk so Main and drafts recover it without a scene push.
        upgraded = if streaming?, do: Map.put(upgraded, "rendering", true), else: upgraded

        if upgraded != previous do
          upgraded = Map.put(upgraded, "version", System.system_time(:microsecond))
          write_manifest(project, upgraded)
          upgraded
        else
          previous
        end

      _ ->
        nil
    end
  end

  # Box-derived anchors can move after geometry lands. Hold their dependency
  # closure through settlement, including children pinned to those anchors.
  defp held(scene, evals) do
    roots =
      for {id, {:ok, eval}} <- evals,
          Enum.any?(eval.uses, fn {kind, _} -> kind == "box" end),
          do: id

    held_closure(scene, evals, MapSet.new(roots))
  end

  defp held_closure(scene, evals, held) do
    more =
      for o <- scene.objects,
          MapSet.member?(held, o.parent) or
            Enum.any?(uses(evals[o.id]), fn {kind, id} ->
              # clay_holes() can read every hardware pose without naming IDs.
              MapSet.member?(held, id) or (kind == "holes" and MapSet.size(held) > 0)
            end),
          do: o.id

    next = Enum.reduce(more, held, &MapSet.put(&2, &1))
    if next == held, do: held, else: held_closure(scene, evals, next)
  end

  # Pending objects keep their last settled pose. Never guess a new object's pose.
  defp ghost(ctx, o) do
    old = ctx.previous[o.id] || object_fields(ctx, o, nil)
    Map.put(old, "ghost", true)
  end

  defp failure({:error, {:carve, msg}}), do: msg
  defp failure({:error, msg}), do: msg
  defp failure({:ok, _}), do: nil

  defp with_failure(row, result) do
    row
    |> put_some("error", failure(result))
    |> put_some("carve_failed", match?({:error, {:carve, _}}, result))
  end

  defp publish_part(ctx, id, result, count, {rows, rendered}) do
    info = rendered(ctx.project, id, result)
    rendered = if info, do: Map.put(rendered, id, info), else: rendered
    row = manifest_object(ctx, Scene.get(ctx.scene, id), info) |> with_failure(result)

    # Keep every cue, but a cache hit needs no new file or scene push. Warnings
    # are computed only at settlement, after the last part and its dependencies.
    rows = Map.put(rows, id, row)
    pending? = count < map_size(rows) or MapSet.size(ctx.held) > 0

    if pending? and row != Map.delete(ctx.previous[id] || %{}, "warnings") do
      objects = Enum.map(ctx.scene.objects, &Map.fetch!(rows, &1.id))

      partial = manifest(ctx, objects, rendered) |> Map.put("rendering", true)

      write_manifest(ctx.project, partial)

      if ctx.project.area do
        Chat.broadcast(ctx.project.area.of, {:area, :rendered, ctx.project.area.id})
      else
        Chat.broadcast(Project.key(ctx.project), {:viewer, :scene, partial})
      end
    end

    kind = if row["error"], do: :part_failed, else: :part_completed
    Workpad.studio_emit(ctx.studio, kind, [id], row)
    {rows, rendered}
  end

  defp waves(ctx) do
    objects = ctx.scene.objects
    rows = if ctx.streaming, do: Map.new(objects, &{&1.id, ghost(ctx, &1)})
    waves(ctx, Enum.map(objects, & &1.id), %{}, {rows, %{}})
  end

  defp waves(_ctx, [], done, _partial), do: done

  defp waves(ctx, pending, done, partial) do
    {ready, blocked} =
      Enum.split_with(pending, fn id -> Enum.all?(deps(ctx, id), &Map.has_key?(done, &1)) end)

    {wave, remaining} =
      if ready == [] do
        {Enum.map(blocked, &{&1, {:error, loop_error(&1, blocked)}}), []}
      else
        {async(ready, &build_one(ctx, &1, done)), blocked}
      end

    {done, partial} =
      Enum.reduce(wave, {done, partial}, fn {id, result}, {completed, partial} ->
        completed = Map.put(completed, id, result)

        partial =
          if ctx.streaming and not MapSet.member?(ctx.held, id),
            do: publish_part(ctx, id, result, map_size(completed), partial),
            else: partial

        {completed, partial}
      end)

    waves(ctx, remaining, done, partial)
  end

  defp loop_error(id, blocked),
    do: "#{id} and #{Enum.join(blocked -- [id], ", ")} use each other in a loop"

  # A part waits for what it uses and for its volumes' primitives.
  defp deps(ctx, id) do
    used = for {_kind, dep} <- ctx.uses[id], dep != id, Scene.get(ctx.scene, dep), do: dep
    Enum.uniq(used ++ Map.get(ctx.volumes, id, []))
  end

  defp build_one(ctx, id, done) do
    o = Scene.get(ctx.scene, id)

    with {:ok, job} <- ctx.jobs[id],
         :ok <- volumes_rendered(ctx, o, done),
         {:ok, rows, identity, notes} <- rows(ctx, o, done) do
      produce(ctx, o, job, rows, identity, notes)
    end
  end

  defp volumes_rendered(ctx, part, done) do
    case Enum.find(Map.get(ctx.volumes, part.id, []), &(not match?({:ok, _}, done[&1]))) do
      nil ->
        :ok

      id ->
        v = Scene.get(ctx.scene, id)
        {:error, "The #{part.name || part.id} didn't render: its #{v.name || v.id} didn't."}
    end
  end

  # What the part reads through the generated library, what those rows depend
  # on (for the cache key), and what the user should hear about them.
  defp rows(ctx, part, done) do
    with {:ok, rows, identity, notes} <- use_rows(ctx, part, done) do
      rows =
        rows
        |> Map.put(:holes, hole_rows(ctx, part))
        |> Map.put(:fit, fit_rows(ctx, part))
        |> Map.put(:laser, laser_rows(ctx, part))

      identity =
        case Clay.Laser.identity(ctx.project, part) do
          nil -> identity
          laser -> [laser | identity]
        end

      {:ok, rows, identity, notes}
    end
  end

  # The measured fit, for parts that call clay_fit; in the defines like holes.
  defp fit_rows(ctx, part) do
    if {"fit", "*"} in ctx.uses[part.id],
      do: ScadLib.fit_rows(ctx.project, ctx.scene, part),
      else: []
  end

  # A laser part's sheet, for parts that read clay_sheet or clay_slot.
  defp laser_rows(ctx, part) do
    if {"laser", "*"} in ctx.uses[part.id],
      do: Clay.Laser.rows(ctx.project, part),
      else: []
  end

  # Hardware holes depend only on the scene and the anchors, so they add no
  # waves; they go in the part's defines, which its cache key covers.
  defp hole_rows(ctx, part) do
    case for({kind, id} <- ctx.uses[part.id], kind in ["holes", "hardware"], do: {kind, id}) do
      [] ->
        []

      used ->
        drawn = for {"hardware", id} <- used, do: id
        Clay.Hardware.hole_rows(ctx.project, ctx.scene, ctx.anchors, part.id, drawn)
    end
  end

  defp use_rows(ctx, part, done) do
    Enum.reduce_while(ctx.uses[part.id], {:ok, @empty_rows, [], []}, fn {kind, id},
                                                                        {:ok, rows, identity,
                                                                         notes} ->
      case row(ctx, part, kind, id, done) do
        {:ok, table, row, ident, more} ->
          {:cont,
           {:ok, Map.update!(rows, table, &(&1 ++ [row])), [ident | identity], notes ++ more}}

        {:skip, _} ->
          {:cont, {:ok, rows, identity, notes}}

        {:error, msg} ->
          {:halt, {:error, msg}}
      end
    end)
  end

  defp row(ctx, part, "negative", id, done) do
    with {:ok, fixture, info} <- dependency(ctx, part, id, done, "clay_negative") do
      [seat | _] = poses = Scene.relative_frames(ctx.scene, id, part.id, ctx.anchors, @samples)

      clearance = clearance(ctx, part, fixture)

      with {:ok, stl, notes} <-
             negative(ctx.project, fixture, info, seated(poses, seat), clearance) do
        {:ok, :negatives, [part.id, id, seat, stl], {:negative, id, seat, stl}, notes}
      end
    end
  end

  defp row(ctx, part, "fixture", id, done) do
    with {:ok, _fixture, info} <- dependency(ctx, part, id, done, "clay_fixture") do
      [seat | _] = Scene.relative_frames(ctx.scene, id, part.id, ctx.anchors, 1)
      {:ok, :fixtures, [part.id, id, seat, info.stl], {:fixture, id, seat, info.key}, []}
    end
  end

  defp row(ctx, part, "object", id, done) do
    with {:ok, _object, info} <- dependency(ctx, part, id, done, "clay_object") do
      {:ok, :objects, [id, info.stl], {:object, id, info.key}, []}
    end
  end

  defp row(ctx, part, "hardware", id, done) do
    with {:ok, _object, info} <- dependency(ctx, part, id, done, "clay_hardware") do
      {:ok, :objects, [id, info.stl], {:object, id, info.key}, []}
    end
  end

  defp row(ctx, part, "box", id, done) do
    with {:ok, object, info} <- dependency(ctx, part, id, done, "clay_box") do
      [seat | _] = Scene.relative_frames(ctx.scene, id, part.id, ctx.anchors, 1)
      box = seated_box(info.bbox, seat)
      clearance = if object.role == "fixture", do: clearance(ctx, part, object), else: 0
      {:ok, :boxes, [part.id, id, box, clearance], {:box, id, box, clearance}, []}
    end
  end

  defp row(_ctx, _part, kind, id, _done), do: {:skip, {kind, id}}

  defp dependency(ctx, part, id, done, call) do
    case {id == part.id, Scene.get(ctx.scene, id), done[id]} do
      {true, _, _} ->
        {:error, "#{call}(#{inspect(id)}) refers to #{part.id} itself"}

      {_, nil, _} ->
        known = ctx.scene.objects |> Enum.map(& &1.id) |> Enum.join(", ")
        {:error, "#{call}(#{inspect(id)}): there is no object #{id} (objects: #{known})"}

      {_, obj, {:ok, info}} ->
        {:ok, obj, info}

      {_, _, _} ->
        {:error, "#{call}(#{inspect(id)}): #{id} didn't render"}
    end
  end

  # The fixture's poses relative to where it sits at t = 0, deduplicated: a
  # fixture without motion is one identity pose.
  defp seated(poses, seat) do
    inv = Math.invert(seat)
    poses |> Enum.map(&(inv |> Math.multiply(&1) |> round_matrix())) |> Enum.dedup()
  end

  # The box around an object's own bounding box placed at `seat`: exact when the
  # object is moved or turned in quarter turns, a little large at other angles.
  defp seated_box(%{min: [x0, y0, z0], max: [x1, y1, z1]}, seat) do
    corners =
      for x <- [x0, x1], y <- [y0, y1], z <- [z0, z1], do: Math.transform_point(seat, [x, y, z])

    for pick <- [&Enum.min/1, &Enum.max/1] do
      for axis <- 0..2,
          do: Float.round(pick.(Enum.map(corners, &Enum.at(&1, axis))) * 1.0, 6) + 0.0
    end
  end

  # A fixture at the default clearance (unset, or set to exactly 0.4) follows
  # the measured slip fit of the carving part's material, so a printer that
  # slides at 0.10 instead of 0.20 cuts its pockets 0.10 tighter. Any other
  # clearance stays as it is.
  defp clearance(ctx, part, fixture) do
    default = Object.default_clearance()

    case fixture.clearance || default do
      ^default ->
        delta = ctx.slips[material(ctx.scene, part)] - Settings.default_fit()["slip"]
        Float.round(max(default + delta, 0.0), 3)

      chosen ->
        chosen
    end
  end

  defp negative(project, fixture, info, poses, clearance) do
    key =
      hash(
        {:negative, sweep_code(), File.read!(info.stl) |> then(&:crypto.hash(:sha256, &1)), poses,
         clearance}
      )

    out = Project.path(project, "out/negative/#{fixture.id}__#{short(key)}.stl")
    # How it was made: the sweep's method and warnings, kept for cached reuse.
    report = Path.rootname(out) <> ".json"

    if File.regular?(out) do
      {:ok, out, negative_notes(fixture, read_json(report))}
    else
      File.mkdir_p!(Path.dirname(out))
      tmp = "#{Path.rootname(out)}.#{System.unique_integer([:positive])}.tmp"
      File.write!(tmp <> ".json", Jason.encode!(%{"matrices" => poses}))

      args = [
        "negative",
        "--mesh",
        info.stl,
        "--poses",
        tmp <> ".json",
        "--clearance",
        to_string(clearance),
        "--out",
        tmp <> ".stl"
      ]

      result =
        with {:ok, done} <- Cli.py(args, timeout: @timeout),
             :ok <- write_json(report, Map.take(done, ["method", "warnings"])),
             :ok <- File.rename(tmp <> ".stl", out) do
          {:ok, out, negative_notes(fixture, done)}
        else
          {:error, reason} -> {:error, "negative space of #{fixture.id}: #{reason}"}
        end

      File.rm(tmp <> ".json")
      File.rm(tmp <> ".stl")
      result
    end
  end

  # The sweep's warnings (a simplified scan, filled hollows, a patched mesh) as
  # the carving part's warnings, so the agent and the user hear why a pocket is
  # looser than asked.
  defp negative_notes(fixture, %{"warnings" => [_ | _] = warnings}),
    do: Enum.map(warnings, &"#{fixture.id}'s pocket: #{&1}.")

  defp negative_notes(_fixture, _report), do: []

  ## One object

  # The key comes first: a part with volumes renders its body under it, to
  # <id>.body.*, and Compose bakes them into <id>.*; one without renders
  # to <id>.* as it always did. The copies keep a cached render when the
  # first volume comes or the last one goes.
  defp produce(ctx, o, job, rows, identity, notes) do
    defines = ScadLib.defines(rows)

    key =
      hash(
        {:render, job.inputs, Map.new(defines, fn {k, {:raw, v}} -> {k, v} end),
         Enum.sort(identity)}
      )

    case Compose.inputs(ctx, o) do
      nil ->
        Compose.demote(ctx.project, o.id, key)
        produce_files(ctx, o, job, rows, notes, key, "")

      inputs ->
        Compose.promote(ctx.project, o.id, key)

        with {:ok, body} <- produce_files(ctx, o, job, rows, notes, key, ".body") do
          case Compose.apply(ctx, o, body, inputs) do
            {:ok, meta, changed} ->
              meta =
                adopt_composed_printability(ctx.project, o.id, meta)
                |> then(&publish_stl(ctx.project, o.id, &1))

              {:ok, Map.put(info(object_path(ctx.project, o.id, "stl"), meta), :changed, changed)}

            # Its body rendered, so the manifest can say removing its volumes fixes it. The
            # :carve tag (and the manifest's carve_failed) covers every volume bake, adds too.
            {:error, msg} ->
              {:error, {:carve, msg}}
          end
        end
    end
  end

  defp produce_files(ctx, o, job, rows, notes, key, stem) do
    project = ctx.project
    defines = ScadLib.defines(rows)
    stl = object_path(project, o.id <> stem, "stl")
    sidecar = object_path(project, o.id <> stem, "json")

    with %{"key" => ^key} = meta <- read_json(sidecar),
         true <- File.regular?(stl),
         true <- not Clay.Laser.part?(o) or File.regular?(Clay.Laser.layers_path(project, o.id)) do
      meta =
        adopt_cached_printability(project, o.id <> stem, meta)
        |> then(&publish_stl(project, o.id <> stem, &1))

      {:ok, info(stl, meta)}
    else
      _ ->
        portable = Sources.portable(project, {:render, job.inputs, rows})

        with {:ok, out} <- adopt_or_run(project, o, job, stl, defines, portable, stem),
             %{} = stats <-
               Stl.stats(stl) || {:error, "#{o.id} rendered to an empty or unreadable STL"} do
          missing =
            for {kind, id} <- Echo.parse(out.echo).missing,
                do: "clay_#{kind}(#{inspect(id)}) found nothing"

          meta = %{
            "key" => key,
            "portable" => portable,
            "bbox" => stats.bbox,
            "stats" =>
              Map.merge(out.stats, %{
                "triangles" => stats.triangles,
                "volume_mm3" => stats.volume_mm3
              }),
            "echo" => Echo.visible(out.echo),
            "warnings" => out.warnings ++ missing,
            "notes" => notes,
            "rows" => rows,
            "printability" => rekey_printability(Map.get(out, :printability), key)
          }

          meta = Stl.publish(stl, meta)
          write_json(sidecar, meta)
          release_staged_check_assets(project, meta["printability"])
          # Through JSON, so a fresh render and a cached one look the same.
          {:ok, info(stl, Jason.decode!(Jason.encode!(meta)))}
        end
    end
  end

  defp publish_stl(project, id, meta) do
    updated = Stl.publish(object_path(project, id, "stl"), meta)
    if updated != meta, do: write_json(object_path(project, id, "json"), updated)
    updated
  end

  defp adopt_or_run(project, o, job, stl, defines, portable, stem) do
    staged = Project.path(project, "out/adopt/#{o.id}#{stem}")

    with false <- Clay.Laser.part?(o),
         %{"portable" => ^portable} = meta <- read_json(staged <> ".json"),
         true <- is_nil(meta["body_key"]),
         :ok <- File.mkdir_p(Path.dirname(stl)),
         :ok <- File.rename(staged <> ".stl", stl) do
      {:ok,
       %{
         stats: meta["stats"] || %{},
         echo: meta["echo"] || [],
         warnings: meta["warnings"] || [],
         printability:
           if(stem == "" and printability_matches?(meta, meta["printability"]),
             do: adopt_printability(project, o.id, meta["printability"])
           )
       }}
    else
      _ -> run(project, o, job, stl, defines)
    end
  end

  defp adopt_cached_printability(project, id, meta) do
    with %{"portable" => portable} when is_binary(portable) <- meta,
         %{"portable" => ^portable, "printability" => report} = staged <-
           read_json(Project.path(project, "out/adopt/#{id}.json")),
         true <- printability_matches?(staged, report),
         %{} = report <- adopt_printability(project, id, report) do
      meta = Map.put(meta, "printability", rekey_printability(report, meta["key"]))
      write_json(object_path(project, id, "json"), meta)
      release_staged_check_assets(project, meta["printability"])
      meta
    else
      _ -> meta
    end
  end

  defp adopt_composed_printability(project, id, meta) do
    staged = Project.path(project, "out/adopt/#{id}")

    # A matching body says nothing about its carves and adds. Compare the final
    # meshes after composition, including when Compose returned a cached result.
    with %{"printability" => report} = source <- read_json(staged <> ".json"),
         true <- printability_matches?(source, report),
         {:ok, checked} <- File.read(staged <> ".stl"),
         {:ok, ^checked} <- File.read(object_path(project, id, "stl")),
         %{} = report <- adopt_printability(project, id, report) do
      meta = Map.put(meta, "printability", rekey_printability(report, meta["key"]))
      write_json(object_path(project, id, "json"), meta)
      release_staged_check_assets(project, meta["printability"])
      meta
    else
      _ -> meta
    end
  end

  defp rekey_printability(%{} = report, key), do: Map.put(report, "render_key", key)
  defp rekey_printability(_report, _key), do: nil

  @doc false
  def stage_printability_mask(src, dst, id) do
    staged = Project.path(dst, "out/adopt/#{id}.json")

    with %{"printability" => %{} = report} = meta <- read_json(staged) do
      mask =
        with %{"path" => file, "h" => h} = mask <- resolve_check_mask(src, report["facet_mask"]),
             {:ok, bytes} <- File.read(file),
             {:ok, mesh} <- File.read(Project.path(dst, "out/adopt/#{id}.stl")),
             true <- bytes_hash(mesh) == mask["mesh_h"],
             {:ok, target, ^h} <-
               Clay.Studio.ReelRetention.stage_check(dst, bytes, ".json", source: file) do
          Map.put(mask, "path", Path.relative_to(target, dst.dir))
        else
          _ -> nil
        end

      write_json(staged, Map.put(meta, "printability", Map.put(report, "facet_mask", mask)))
      release_staged_check_assets(dst, mask)
    end

    :ok
  end

  defp adopt_printability(project, id, %{} = report) do
    from = Project.path(project, "out/adopt/#{id}.printability.png")
    to = Project.path(project, "out/printability/#{id}/printability.png")

    if File.regular?(from) do
      File.mkdir_p!(Path.dirname(to))
      File.rename!(from, to)

      mask =
        with %{} = mask <- resolve_check_mask(project, report["facet_mask"]),
             {:ok, mesh} <- File.read(stl_path(project, id)),
             true <- bytes_hash(mesh) == mask["mesh_h"] do
          adopt_check_mask(project, mask)
        else
          _ -> nil
        end

      report
      |> Map.put("image", Path.relative_to(to, project.dir))
      |> Map.put(
        "facet_mask",
        if(mask, do: Map.update!(mask, "path", &Path.relative_to(&1, project.dir)))
      )
    end
  end

  defp adopt_printability(_project, _id, _report), do: nil

  defp adopt_check_mask(project, %{"path" => path, "h" => h} = mask) do
    rel = Path.relative_to(Path.expand(path, project.dir), project.dir)

    with {:ok, safe} <- Clay.Projects.safe_path(project, rel),
         {:ok, bytes} <- File.read(safe),
         {:ok, dest, ^h} <-
           Clay.Studio.ReelRetention.stage_check(project, bytes, Path.extname(safe), source: safe) do
      if String.starts_with?(rel, ".clay/out/printability/"), do: File.rm(safe)
      Map.put(mask, "path", dest)
    else
      _ -> nil
    end
  end

  defp adopt_check_mask(_project, _mask), do: nil

  # A laser part's 2D layers become a flat part as thick as its sheet (docs/LASER.md 3).
  defp run(project, o, %{kind: :scad} = job, stl, defines) do
    defines = Map.merge(job.defines, defines)

    if Clay.Laser.part?(o) do
      thickness = Clay.Laser.sheet(project, o.laser["material"])["thickness"]
      Clay.Laser.render(job.file, stl, defines, thickness)
    else
      Scad.render_file(job.file, stl, defines: defines, cd: project.dir)
    end
  end

  defp run(_project, _o, %{kind: :mesh, file: file}, stl, _defines) do
    File.mkdir_p!(Path.dirname(stl))
    tmp = "#{stl}.#{System.unique_integer([:positive])}.tmp"

    with :ok <- File.cp(file, tmp), :ok <- File.rename(tmp, stl) do
      {:ok, %{stl: stl, stats: %{}, echo: [], warnings: []}}
    else
      {:error, reason} -> {:error, "couldn't copy #{file}: #{:file.format_error(reason)}"}
    end
  end

  defp info(stl, meta) do
    bbox = meta["bbox"]

    %{
      stl: stl,
      key: meta["key"],
      h: meta["h"],
      bbox: bbox && %{min: bbox["min"], max: bbox["max"], size: bbox["size"]},
      stats: meta["stats"] || %{},
      echo: meta["echo"] || [],
      warnings: meta["warnings"] || [],
      notes: meta["notes"] || [],
      rows:
        Map.new(@empty_rows, fn {k, _} -> {k, get_in(meta, ["rows", to_string(k)]) || []} end),
      # What carving measured, for a part with volumes (Compose).
      compose: meta["body_key"] && Map.take(meta, ~w(volumes pieces repaired))
    }
  end

  ## Manifest, back-compat files, broadcast

  defp finish(ctx, evals, results, opts) do
    %{project: project, scene: scene, anchors: anchors} = ctx

    failed = for {id, {:error, _} = result} <- results, into: %{}, do: {id, failure(result)}

    rendered = rendered_parts(project, results)

    pin_warnings =
      for(
        {id, parent, anchor} <- Scene.missing_anchors(scene, anchors),
        do:
          {id, "pinned to #{parent}'s anchor #{inspect(anchor)}, which #{parent} doesn't publish"}
      ) ++
        for {id, at} <- Scene.missing_mates(scene, anchors),
            do: {id, "mated by its own anchor #{inspect(at)}, which it doesn't publish"}

    zone_effects = Compose.measure_zones(ctx, rendered)

    raw_effects =
      for {id, %{compose: %{} = c}} <- rendered, into: %{} do
        {id, c}
      end
      |> Map.merge(zone_effects, fn _id, a, b ->
        Map.update(a, "volumes", b["volumes"] || %{}, &Map.merge(&1, b["volumes"] || %{}))
      end)

    carved = Volume.notes(scene, raw_effects)

    warnings =
      Map.new(scene.objects, fn o ->
        eval = with {:ok, e} <- evals[o.id], do: e.problems, else: (_ -> [])
        notes = if info = rendered[o.id], do: info.notes, else: []

        {o.id,
         eval ++
           for({id, w} <- pin_warnings, id == o.id, do: w) ++ notes ++ Map.get(carved, o.id, [])}
      end)

    ScadLib.write(project, tables(rendered))
    unsettled? = Enum.any?(warnings, fn {_, rows} -> @unsettled in rows end)

    objects =
      for o <- scene.objects do
        if unsettled? and MapSet.member?(ctx.held, o.id) do
          ghost(ctx, o)
          |> Map.put(
            "error",
            "Anchors did not settle. Showing the last settled result when available."
          )
        else
          manifest_object(ctx, o, rendered[o.id])
          |> with_failure(results[o.id])
          |> put_some("warnings", warnings[o.id] != [] && warnings[o.id])
        end
      end

    manifest = manifest(ctx, objects, rendered)
    write_manifest(project, manifest)
    copy_model(project, scene, rendered, failed)
    prune(ctx, rendered)

    if opts[:broadcast] != false do
      for id <- ctx.held, Scene.get(scene, id) do
        row = Enum.find(manifest["objects"], &(&1["id"] == id))
        kind = if failed[id] || row["ghost"], do: :part_failed, else: :part_completed
        Workpad.studio_emit(ctx.studio, kind, [id], row)
      end

      Workpad.studio_emit(
        ctx.studio,
        if(failed == %{} and not unsettled?, do: :render_completed, else: :render_failed),
        [],
        %{version: manifest["version"], errors: failed, settled: not unsettled?}
      )

      Chat.broadcast(Clay.Project.key(project), {:viewer, :scene, manifest})

      if project.area,
        do: Chat.broadcast(project.area.of, {:area, :rendered, project.area.id})

      if failed != %{}, do: broadcast_render_error(project, error_text(failed))
    end

    objects =
      Map.new(rendered, fn {id, info} ->
        {id,
         %{info | warnings: info.warnings ++ warnings[id]}
         |> Map.take([:stl, :bbox, :stats, :echo, :warnings, :changed])}
      end)

    views =
      if opts[:views] != false and rendered != %{}, do: views(project, scene, anchors, rendered)

    if failed == %{},
      do: {:ok, %{manifest: manifest, objects: objects, anchors: anchors, views: views}},
      else: {:error, failed}
  end

  defp broadcast_rendering(%Project{area: %{id: id, of: parent}}),
    do: Chat.broadcast(parent, {:area, :rendering, id})

  defp broadcast_rendering(project),
    do: Chat.broadcast(Project.key(project), {:rendering, :started})

  defp broadcast_render_error(project, message) do
    Chat.broadcast(Project.key(project), {:render_error, message})

    if project.area,
      do: Chat.broadcast(project.area.of, {:area, :render_error, project.area.id, message})
  end

  # A failed object keeps its last good STL, including its negatives.
  defp rendered_parts(project, results) do
    Map.new(results, fn {id, result} -> {id, rendered(project, id, result)} end)
    |> reject_nil()
  end

  defp rendered(_project, _id, {:ok, info}), do: info

  defp rendered(project, id, _failed) do
    stl = object_path(project, id, "stl")

    with %{} = meta <- read_json(object_path(project, id, "json")),
         true <- File.regular?(stl) do
      info(stl, publish_stl(project, id, meta))
    else
      _ -> nil
    end
  end

  defp reject_nil(map), do: for({k, v} <- map, v != nil, into: %{}, do: {k, v})

  defp tables(rendered) do
    rows =
      Enum.reduce(rendered, @empty_rows, fn {_id, info}, acc ->
        Map.merge(acc, info.rows, fn _k, a, b -> a ++ b end)
      end)

    %{rows | objects: Enum.sort(for {id, info} <- rendered, do: [id, info.stl])}
  end

  defp manifest_object(%{scene: scene, anchors: anchors} = ctx, o, info) do
    object_fields(ctx, o, info)
    |> Map.put("matrix", round_matrix(Scene.world_matrix(scene, o.id, anchors, 0)))
    |> Map.put(
      "anchors",
      Map.new(anchors[o.id] || %{}, fn {name, m} -> {name, round_matrix(m)} end)
    )
    |> Map.merge(motion_frames(scene, o.id, anchors))
  end

  defp object_fields(%{project: project, scene: scene, anchors: anchors}, o, info) do
    %{
      "id" => o.id,
      "name" => o.name,
      "role" => o.role,
      "color" => o.color,
      "visible" => o.visible,
      "parent" => o.parent,
      "anchor" => o.anchor,
      "url" => info && object_url(project, o, info),
      "h" => info && info.h,
      "bbox" =>
        info && %{"min" => info.bbox.min, "max" => info.bbox.max, "size" => info.bbox.size}
    }
    |> Map.merge(hardware_fields(scene, o, anchors))
    |> put_some("source", o.source["type"] == "primitive" && o.source)
    |> put_some(
      "volume",
      o.role == "volume" && %{"kind" => o.volume["kind"], "of" => Volume.of(scene, o)}
    )
    |> put_some("laser", Clay.Laser.part?(o) && o.laser["material"])
    |> put_some("marks", laser_marks(project, o, info))
    |> put_some("paint", paint(project, o, info))
  end

  defp manifest(%{project: project, scene: scene, anchors: anchors}, objects, rendered) do
    negatives =
      for {_id, info} <- rendered, [part, fixture, seat, stl] <- info.rows.negatives do
        %{
          "part" => part,
          "fixture" => fixture,
          "url" =>
            file_url(
              project,
              stl,
              stl |> Path.basename(".stl") |> String.split("__") |> List.last()
            ),
          "matrix" =>
            round_matrix(Math.multiply(Scene.world_matrix(scene, part, anchors, 0), seat))
        }
      end

    %{
      "version" => System.system_time(:microsecond),
      "objects" => objects,
      "negatives" => negatives,
      "collisions" => []
    }
  end

  # A laser part's burn film, which the viewer draws dark on its engraving and scores.
  defp laser_marks(project, %Object{} = o, %{stl: stl, key: key}) do
    marks = Clay.Laser.marks_path(stl)

    if Clay.Laser.part?(o) and File.regular?(marks) do
      material = Clay.Laser.material(o.laser["material"]) || %{}

      %{
        "url" => file_url(project, marks, short(key)),
        "color" => material["engrave_color"] || "#5b3a1e"
      }
    end
  end

  defp laser_marks(_project, _o, _info), do: nil

  # A part's AMS paint (print_extras), which the viewer draws face by face: one byte per STL face,
  # 0 no paint and k the k-th paint entry, whose colour is colors[k - 1] (nil for an eraser).
  # Only while it was painted on this render.
  defp paint(project, %Object{role: "part", print: %{} = print}, %{stl: stl, key: key}) do
    extras = get_in(print, ["extras", "print_extras"]) || %{}

    with %{"file" => file, "colors" => [_ | _] = colors} <- extras["view"],
         {:ok, path} <- Clay.SafePath.resolve(project.dir, file),
         true <- File.regular?(path),
         {:ok, body} <- File.read(stl),
         true <- extras["mesh_sha256"] == Base.encode16(:crypto.hash(:sha256, body), case: :lower) do
      %{"url" => Clay.Downloads.fetch_url(project, file, short(key)), "colors" => colors}
    else
      _ -> nil
    end
  end

  defp paint(_project, _o, _info), do: nil

  # A scan's GLB beside its STL (the reference, imported scans) carries the photo
  # colours for the viewer's Photo toggle; it's the same mesh in the same frame.
  # Parts keep their STL, which is what the download links hand out.
  defp object_url(project, %Object{role: role, source: %{"type" => "mesh", "file" => file}}, info)
       when role != "part" do
    glb = Path.rootname(Path.expand(file, project.dir)) <> ".glb"
    stl = if info.h, do: Stl.asset(info.stl, info.h), else: info.stl
    file_url(project, if(File.regular?(glb), do: glb, else: stl), short(info.key))
  end

  defp object_url(project, _o, info),
    do:
      file_url(
        project,
        if(info.h, do: Stl.asset(info.stl, info.h), else: info.stl),
        short(info.key)
      )

  defp put_some(map, _key, value) when value in [nil, false], do: map
  defp put_some(map, key, value), do: Map.put(map, key, value)

  # A hardware row says what it is and, with more than one copy, where each
  # copy sits relative to the row's matrix (the first copy), so motion frames
  # move them all (docs/ASSEMBLY.md 2.6).
  defp hardware_fields(scene, %Object{role: "hardware", source: source} = o, anchors) do
    [first | _] = copies = Scene.instance_matrices(scene, o.id, anchors, 0)
    inv = Math.invert(first)

    fields = %{
      "hardware" => %{
        "item" => source["item"],
        "length" => Clay.Hardware.length_mm(source),
        "count" => length(copies),
        "label" => Clay.Hardware.label(source, length(copies))
      }
    }

    if length(copies) > 1,
      do: Map.put(fields, "instances", Enum.map(copies, &round_matrix(Math.multiply(inv, &1)))),
      else: fields
  end

  defp hardware_fields(_scene, _o, _anchors), do: %{}

  # World poses at t = i/24 plus every keyframe time on the object's chain, so
  # the viewer's scrubber passes exactly through the corners of a path.
  defp motion_frames(scene, id, anchors) do
    if Scene.moving?(scene, id) do
      times = Scene.sample_times(scene, [id], @samples)

      %{
        "times" => Enum.map(times, &Float.round(&1 * 1.0, 6)),
        "frames" => Enum.map(times, &round_matrix(Scene.world_matrix(scene, id, anchors, &1)))
      }
    else
      %{}
    end
  end

  # A finished manifest refreshes the project's card; a render's partial ones don't.
  defp write_manifest(project, manifest) do
    path = manifest_path(project)
    tmp = "#{path}.#{System.unique_integer([:positive])}.tmp"
    File.mkdir_p!(Path.dirname(path))
    File.write!(tmp, Jason.encode_to_iodata!(manifest))
    File.rename!(tmp, path)
    unless manifest["rendering"], do: Clay.Projects.refresh_card(project)
  end

  # model.stl is the first part, for downloads, the slicer and older callers. A
  # scene without a part has none.
  defp copy_model(project, scene, rendered, failed) do
    case Enum.find(scene.objects, &(&1.role == "part")) do
      nil ->
        File.rm(Project.model_stl(project))

      %Object{id: id} ->
        with false <- Map.has_key?(failed, id),
             %{stl: stl} <- rendered[id] do
          tmp = "#{Project.model_stl(project)}.#{System.unique_integer([:positive])}.tmp"
          File.cp!(stl, tmp)
          File.rename!(tmp, Project.model_stl(project))
        end
    end
  end

  # Files of objects that left the scene, a body and its compose spec once
  # nothing changes it, a holes render once no add needs it (Compose), and
  # negatives nothing uses any more.
  defp prune(%{project: project, scene: scene} = ctx, rendered) do
    ids = MapSet.new(scene.objects, & &1.id)
    keep = MapSet.new(for {_id, info} <- rendered, [_, _, _, stl] <- info.rows.negatives, do: stl)

    holed =
      MapSet.new(
        for {id, info} <- rendered,
            Compose.holes(ctx, Scene.get(scene, id), info.rows),
            do: id
      )

    for path <- Path.wildcard(Project.path(project, "out/{objects,gen}/*")),
        name = Path.basename(path),
        [id | rest] = String.split(name, "."),
        String.contains?(name, ".tmp") or not MapSet.member?(ids, id) or
          stale?(
            rest,
            Map.has_key?(ctx.volumes, id),
            MapSet.member?(holed, id),
            Map.has_key?(ctx.zones, id)
          ),
        do: File.rm(path)

    # Keep the current immutable mesh and one preceding version per object.
    # Replay retention will acquire its own links before publication (H1).
    for o <- scene.objects do
      current = rendered[o.id] && rendered[o.id].h

      versions =
        Path.wildcard(object_path(project, o.id, "*.stl"))
        |> Enum.filter(fn file ->
          file
          |> String.replace_prefix(object_path(project, o.id, ""), "")
          |> then(&Regex.match?(~r/^[a-f0-9]{64}\.stl$/, &1))
        end)
        |> Enum.sort_by(fn file -> File.stat!(file, time: :posix).mtime end, :desc)

      shown_hash = get_in(ctx.previous, [o.id, "h"])

      previous =
        Enum.find(
          versions,
          &(shown_hash != current and String.ends_with?(&1, ".#{shown_hash}.stl"))
        ) ||
          Enum.find(versions, &(not String.ends_with?(&1, ".#{current}.stl")))

      for file <- versions, file != previous and not String.ends_with?(file, ".#{current}.stl") do
        File.rm(file)
        File.rm(file <> ".gz")
      end
    end

    for path <- Path.wildcard(Project.path(project, "out/negative/*.{stl,json}")),
        not MapSet.member?(keep, Path.rootname(path) <> ".stl"),
        do: File.rm(path)
  end

  defp stale?(["holes" | _], _composed?, holed?, _zoned?), do: not holed?
  defp stale?(["zones" | _], _composed?, _holed?, zoned?), do: not zoned?

  defp stale?([kind | _], composed?, _holed?, _zoned?) when kind in ~w(body compose),
    do: not composed?

  defp stale?(_rest, _composed?, _holed?, _zoned?), do: false

  defp error_text(failed), do: Enum.map_join(failed, "\n\n", fn {id, log} -> "#{id}: #{log}" end)

  defp views(project, scene, anchors, rendered) do
    case look_at(project, scene, anchors, rendered, out: Project.views_png(project)) do
      {:ok, path} ->
        path

      {:error, @linked} ->
        nil

      {:error, msg} ->
        Logger.warning("#{project.slug}: look failed, drawing the old views instead: #{msg}")
        legacy_views(project)
    end
  end

  # Drawn beside views.png and renamed over it, so a timeout never leaves half a picture.
  defp legacy_views(project) do
    ref = if Project.reference?(project), do: ["--ref", Project.reference_stl(project)], else: []
    out = Project.views_png(project)
    tmp = "#{Path.rootname(out)}.#{System.unique_integer([:positive])}.tmp.png"
    args = ["views", "--model", Project.model_stl(project), "--out", tmp] ++ ref

    try do
      with true <- Project.model?(project),
           {:ok, _} <- Cli.py(args, timeout: @timeout),
           :ok <- File.rename(tmp, out) do
        out
      else
        _ -> nil
      end
    after
      File.rm(tmp)
    end
  end

  ## Manifest access

  def manifest_path(%Project{} = project), do: Project.path(project, "out/scene.json")

  @doc "The last render's manifest, or `nil`."
  def manifest(%Project{} = project), do: read_json(manifest_path(project))

  @doc """
  Updates an existing `out/scene.json` with current scene properties (color,
  visibility, name, role, parent, anchor, world matrix, motion frames), drops
  removed objects, and optionally merges copied rows from `:from` without
  running OpenSCAD. Leaves an unrendered project without a manifest untouched.
  """
  def sync_manifest(%Project{} = project, opts \\ []) do
    with %{"objects" => prev_objects} = prev when is_list(prev_objects) <- manifest(project),
         {:ok, scene} <- Scene.read(project) do
      anchors = Scene.cached_anchors(project)
      prev_by_id = Map.new(prev_objects, &{&1["id"], &1})
      from_by_id = source_rows(opts[:from], opts[:parent])
      copied = MapSet.new(opts[:copied] || [])
      renames = reverse_renames(opts[:as])

      objects =
        for o <- scene.objects,
            base =
              Map.get(prev_by_id, o.id) ||
                if(MapSet.member?(copied, o.id),
                  do: Map.get(from_by_id, Map.get(renames, o.id, o.id))
                ),
            is_map(base) do
          patch_manifest_row(base, scene, o, anchors)
        end

      updated =
        prev
        |> Map.put("version", System.system_time(:microsecond))
        |> Map.put("objects", objects)

      write_manifest(project, updated)
      {:ok, updated}
    else
      _ -> :no_manifest
    end
  end

  @doc """
  Patches style-only fields (`color`, `visible`, `name`) of an already-rendered
  object in `out/scene.json` without triggering an OpenSCAD rebuild. Returns
  `{:ok, manifest}` if patched, or `:miss` when the object has no manifest row
  yet and needs a real render.
  """
  def patch_manifest_style(%Project{} = project, id, %Object{} = object) do
    case manifest(project) do
      %{"objects" => objects} = current when is_list(objects) ->
        if Enum.any?(objects, &(&1["id"] == id)) do
          updated_objects =
            Enum.map(objects, fn
              %{"id" => ^id} = row ->
                row
                |> Map.put("color", object.color)
                |> Map.put("visible", object.visible)
                |> Map.put("name", object.name)

              row ->
                row
            end)

          version =
            case current["version"] do
              v when is_integer(v) -> v + 1
              _ -> System.system_time(:millisecond)
            end

          patched =
            current
            |> Map.put("objects", updated_objects)
            |> Map.put("version", version)

          write_manifest(project, patched)
          Chat.broadcast(Project.key(project), {:viewer, :scene, patched})
          {:ok, patched}
        else
          :miss
        end

      _ ->
        :miss
    end
  end

  @doc """
  Patches world `matrix`, `parent`, and `anchor` on existing manifest rows from
  `scene` without triggering an OpenSCAD rebuild. Returns `{:ok, manifest}` when
  every updated id already has a manifest row, or `:miss` if a render is needed.
  """
  def patch_manifest_transforms(%Project{} = project, %Scene{} = scene, ids)
      when is_list(ids) do
    case manifest(project) do
      %{"objects" => objects} = current when is_list(objects) ->
        present = MapSet.new(objects, & &1["id"])

        if Enum.all?(ids, &MapSet.member?(present, &1)) do
          anchors =
            for %{"id" => id, "anchors" => %{} = a} <- objects, into: %{}, do: {id, a}

          updated_objects =
            Enum.map(objects, fn %{"id" => id} = row ->
              case Scene.get(scene, id) do
                %Object{} = o ->
                  row
                  |> Map.put("parent", o.parent)
                  |> Map.put("anchor", o.anchor)
                  |> Map.put("matrix", round_matrix(Scene.world_matrix(scene, id, anchors, 0)))

                nil ->
                  row
              end
            end)

          version =
            case current["version"] do
              v when is_integer(v) -> v + 1
              _ -> System.system_time(:millisecond)
            end

          patched =
            current
            |> Map.put("objects", updated_objects)
            |> Map.put("version", version)

          write_manifest(project, patched)
          Chat.broadcast(Project.key(project), {:viewer, :scene, patched})
          {:ok, patched}
        else
          :miss
        end

      _ ->
        :miss
    end
  end

  @doc """
  Lightweight non-geometry patch for one scene object (color, visibility,
  transform/matrix, motion), carried by studio cues so contender tiles update
  without waiting for a render.
  """
  def object_patch(%Project{} = project, id) when is_binary(id) do
    with {:ok, scene} <- Scene.read(project),
         %Object{} = o <- Scene.get(scene, id) do
      anchors = Scene.cached_anchors(project)

      %{
        "id" => o.id,
        "name" => o.name,
        "role" => o.role,
        "color" => o.color,
        "visible" => o.visible,
        "parent" => o.parent,
        "anchor" => o.anchor,
        "matrix" => round_matrix(Scene.world_matrix(scene, o.id, anchors, 0))
      }
      |> Map.merge(motion_frames(scene, o.id, anchors))
    else
      _ -> nil
    end
  end

  defp patch_manifest_row(base, scene, o, anchors) do
    base
    |> Map.put("id", o.id)
    |> Map.put("name", o.name)
    |> Map.put("role", o.role)
    |> Map.put("color", o.color)
    |> Map.put("visible", o.visible)
    |> Map.put("parent", o.parent)
    |> Map.put("anchor", o.anchor)
    |> Map.put("matrix", round_matrix(Scene.world_matrix(scene, o.id, anchors, 0)))
    |> Map.drop(["frames", "times"])
    |> Map.merge(motion_frames(scene, o.id, anchors))
  end

  defp source_rows(%Project{area: %{id: id}}, %Project{} = parent) do
    case Clay.Workpad.Drafts.viewer_manifest(parent, id) do
      %{"objects" => objects} when is_list(objects) -> Map.new(objects, &{&1["id"], &1})
      _ -> %{}
    end
  end

  defp source_rows(%Project{} = src, _parent) do
    case manifest(src) do
      %{"objects" => objects} when is_list(objects) -> Map.new(objects, &{&1["id"], &1})
      _ -> %{}
    end
  end

  defp source_rows(_, _), do: %{}

  defp reverse_renames(as) when is_map(as),
    do: for({from, to} <- as, is_binary(from) and is_binary(to), into: %{}, do: {to, from})

  defp reverse_renames(_), do: %{}

  @doc """
  Authorized asset URL of `manifest`, already read so a mount reads it once,
  versioned by the manifest's own version (milliseconds), so two renders
  within a second still get different URLs.
  """
  def manifest_url(%Project{} = project, %{"version" => v}),
    do: file_url(project, manifest_path(project), v)

  def manifest_url(%Project{} = project, _manifest),
    do: Project.url(project, manifest_path(project))

  ## Fit check

  @doc """
  Checks every fixture and context object against every part, every fixture
  against the context, and fixtures against each other, all along the motion
  (docs/SCENES.md, "Fit check"). Renders first, so the check sees the current
  scene. Re-broadcasts the manifest with `"collisions"`, which viewers draw in red.
  """
  def check_fit(%Project{} = project) do
    context = check_context(project)

    locked(project, fn ->
      with :ok <- inside(project),
           {:ok, scene} <- Scene.read(project),
           {:ok, result} <- render_for(project) do
        fit(project, scene, result, context)
      end
    end)
  end

  defp render_for(project) do
    case do_render(project, views: false, broadcast: not is_nil(project.area)) do
      {:ok, result} -> {:ok, result}
      {:error, failed} -> {:error, "fix the render first:\n" <> error_text(failed)}
    end
  end

  defp fit(project, scene, %{manifest: manifest, objects: objects}, context) do
    checked = for o <- scene.objects, o.role in ~w(part fixture context), objects[o.id], do: o
    pairs = fit_pairs(scene, checked)
    # The render's manifest rounds anchors, and validate_check/2 reads them from it.
    # Measure with the same anchors so the published frames validate.
    anchors = Scene.cached_anchors(project)

    if pairs == [] do
      # Nothing was measured, so there is nothing to replay.
      {:ok,
       %{
         "pairs" => [],
         "verdict" =>
           "Nothing to check: fit needs a part and a fixture or context object, or a fixture and context."
       }}
    else
      dir = Project.path(project, "out/fit")
      :ok = Clay.SafePath.rm_rf(dir)
      File.mkdir_p!(dir)
      ids = pairs |> Enum.flat_map(&Tuple.to_list/1) |> Enum.uniq()
      # One set of times for every object, with the keyframes of all their chains,
      # so two objects are always compared at the same t and no path corner is cut.
      times = Scene.sample_times(scene, ids, @samples)

      spec = %{
        "times" => times,
        "objects" =>
          for id <- ids, o = Scene.get(scene, id) do
            %{
              "id" => id,
              "role" => o.role,
              "stl" => objects[id].stl,
              "clearance" => o.clearance || Object.default_clearance(),
              "frames" =>
                if(Scene.moving?(scene, id),
                  do: Enum.map(times, &Scene.world_matrix(scene, id, anchors, &1)),
                  else: [Scene.world_matrix(scene, id, anchors, 0)]
                )
            }
          end,
        "pairs" => Enum.map(pairs, &Tuple.to_list/1)
      }

      spec_path = Path.join(dir, "spec.json")
      File.write!(spec_path, Jason.encode!(spec))

      with {:ok, done} <-
             Cli.py(["fit", "--spec", spec_path, "--out-dir", dir], timeout: @timeout) do
        version = System.os_time(:millisecond)
        names = Map.new(scene.objects, &{&1.id, &1.name})

        collisions =
          for p <- done["pairs"] || [],
              p["status"] == "interferes",
              p["collision_stl"],
              c = collision(project, p, names),
              not is_nil(c),
              do: c

        manifest = %{manifest | "version" => version, "collisions" => collisions}
        write_manifest(project, manifest)
        Chat.broadcast(Clay.Project.key(project), {:viewer, :scene, manifest})

        replay =
          Map.merge(done["checked"] || %{}, %{
            "pairs" =>
              Enum.map(done["pairs"] || [], fn pair ->
                pair
                |> Map.delete("collision_stl")
                |> Map.put("collision", check_asset(project, pair["collision_stl"]))
              end),
            "joints" => replay_joints(project, scene, anchors),
            "motion" => replay_motion(scene, ids)
          })

        replay_url =
          publish_check(
            project,
            "fit",
            replay,
            Workpad.fit_check(done["pairs"] || [], []),
            context
          )

        {:ok,
         done
         |> Map.drop(["event", "elapsed_s"])
         |> Map.put("collisions", collisions)
         |> Map.put("replay_url", replay_url)}
      end
    end
  end

  defp collision(project, pair, names) do
    %{"other" => other, "part" => part} = pair
    mm3 = pair["max_interference_mm3"]
    t = pair["worst_t"]
    asset = check_asset(project, pair["collision_stl"])

    if asset && is_number(mm3) && is_number(t) && finite_data?([mm3, t]) do
      %{
        "id" => "#{other}__#{part}",
        "other" => other,
        "part" => part,
        "url" => asset["url"],
        "label" =>
          "#{names[other]} hits #{names[part]}: #{round(mm3)} mm³ at t = #{Float.round(t * 1.0, 2)}"
      }
    end
  end

  # Mover and body: every fixture and context object against every part, every
  # fixture against the context, and two fixtures when one of them moves, unless
  # one is pinned under the other (a sub-object).
  defp fit_pairs(scene, objects) do
    [parts, fixtures, context] =
      Enum.map(~w(part fixture context), fn role -> Enum.filter(objects, &(&1.role == role)) end)

    moving? = &Scene.moving?(scene, &1.id)

    # Laser panels meet at finger joints and slots cut to fit: two that share solid don't go together.
    panels = Enum.filter(parts, &Clay.Laser.part?/1)

    for(o <- objects, o.role != "part", p <- parts, do: {o.id, p.id}) ++
      for(f <- fixtures, c <- context, do: {f.id, c.id}) ++
      for(
        {a, i} <- Enum.with_index(panels),
        {b, j} <- Enum.with_index(panels),
        i < j,
        do: {a.id, b.id}
      ) ++
      for {f, i} <- Enum.with_index(fixtures),
          {g, j} <- Enum.with_index(fixtures),
          i < j,
          moving?.(f) or moving?.(g),
          f.id not in ancestors(scene, g.id) and g.id not in ancestors(scene, f.id),
          do: if(moving?.(f), do: {f.id, g.id}, else: {g.id, f.id})
  end

  defp ancestors(scene, id) do
    case Scene.get(scene, id) do
      %Object{parent: parent} when is_binary(parent) -> [parent | ancestors(scene, parent)]
      _ -> []
    end
  end

  ## Look

  @doc """
  Draws the scene with `clay-py look` and returns the PNG's path. Options:

    * `views`: view names (`#{Enum.join(Enum.sort(Look.presets()), "`, `")}`) or maps with
      `title`, `azimuth`, `elevation`, `fit` (ids, or `"all"`), `zoom`, `ortho`, and
      `center` (a world point to aim at) with `size` (mm across the view there).
      Default: iso, front, right and top, or two views of the cut with `section`.
    * `section`: `%{"axis" => "x" | "y" | "z", "offset" => mm, "keep" => "below" | "above"}`
    * `highlight`: ids drawn in a strong colour, with everything else dimmed
    * `hide`: ids left out
    * `t`: motion time from 0 (seated) to 1 (default 0)
    * `explode`: spread objects apart by this factor (default 0)
    * `size`: `[w, h]` or one number (default 1200)
    * `markers`: `[%{"at" => [x, y, z], "label" => "1", "color" => "#hex"}]`
    * `extra`: more `clay-py look` objects drawn as given, such as collision volumes (world frame)
    * `out`: where to write the PNG (default `.clay/out/looks/<time>.png`)
    * `legend`: false leaves out the footer naming the objects and views (default true)

  Uses the last render; renders first when there is none.
  """
  def look(%Project{} = project, opts \\ []) do
    with {:ok, rendered} <- last_render(project),
         :ok <- inside(project),
         {:ok, scene} <- Scene.read(project) do
      look_at(project, scene, Scene.cached_anchors(project), rendered, opts)
    end
  end

  # A render that refuses a link says so. look/2 checks the folders before it writes anything.
  defp last_render(project) do
    with nil <- manifest(project),
         {:error, %{"scene" => @linked}} <- render(project, views: false) do
      {:error, @linked}
    else
      _ -> rendered(project)
    end
  end

  defp rendered(project) do
    case manifest(project) do
      %{"objects" => objects} ->
        rendered =
          for %{"id" => id, "bbox" => %{} = bbox} <- objects,
              stl = object_path(project, id, "stl"),
              File.regular?(stl),
              into: %{},
              do: {id, %{stl: stl, bbox: %{min: bbox["min"], max: bbox["max"]}}}

        {:ok, rendered}

      _ ->
        {:error, "nothing is rendered yet, and rendering failed"}
    end
  end

  defp look_at(project, scene, anchors, rendered, opts) do
    out = opts[:out] || Project.path(project, "out/looks/#{System.os_time(:millisecond)}.png")

    with :ok <- inside(project, Path.dirname(out)),
         {:ok, spec} <- Look.spec(scene, anchors, rendered, opts),
         :ok <-
           if(spec["objects"] == [],
             do: {:error, "nothing to look at: no rendered, visible objects"},
             else: :ok
           ) do
      File.mkdir_p!(Path.dirname(out))
      tmp = "#{Path.rootname(out)}.#{System.unique_integer([:positive])}.tmp"
      File.write!(tmp <> ".json", Jason.encode!(spec))

      result =
        Cli.py(["look", "--spec", tmp <> ".json", "--out", tmp <> ".png"], timeout: @timeout)

      File.rm(tmp <> ".json")

      case result do
        {:ok, _done} ->
          File.rename!(tmp <> ".png", out)
          if opts[:out] == nil, do: prune_looks(Path.dirname(out))
          {:ok, out}

        {:error, msg} ->
          File.rm(tmp <> ".png")
          {:error, msg}
      end
    end
  end

  defp prune_looks(dir) do
    dir
    |> Path.join("*.png")
    |> Path.wildcard()
    |> Enum.sort(:desc)
    |> Enum.drop(40)
    |> Enum.each(&File.rm/1)
  end

  ## Printability

  @doc """
  Overhangs, thin walls, islands and bed contact of a part (the first part
  when `id` is nil). A laser part gets its cuttability check instead
  (`Clay.Laser.check/2`), in the same shape. `rotate` checks another print pose,
  in Euler degrees, set down on the bed without changing the part's design.
  """
  def printability(%Project{} = project, id \\ nil, rotate \\ nil) do
    context = check_context(project)

    locked(project, fn ->
      with :ok <- inside(project),
           {:ok, scene} <- Scene.read(project),
           {:ok, part} <- part(scene, id),
           rotate = print_rotation(part, rotate),
           {:ok, report} <- check_printability(project, part, rotate) do
        report =
          if Clay.Laser.part?(part), do: report, else: Clay.Export.Seams.annotate(report, part)

        save_printability(project, part.id, report, rotate, context)
      end
    end)
  end

  defp save_printability(project, id, report, rotate, context) do
    meta = read_json(object_path(project, id, "json"))
    report = report |> Map.put("rotate", rotate) |> rekey_printability(meta["key"])

    report = Map.put(report, "facet_mask", import_check_mask(project, report["facet_mask"]))

    # Render metadata owns the check. Relative image paths also survive folder moves.
    saved =
      Map.update(report, "image", nil, fn image ->
        with true <- is_binary(image),
             {:ok, rel} <- Clay.Projects.relative_path(project, image),
             do: rel,
             else: (_ -> nil)
      end)

    saved =
      Map.update(saved, "facet_mask", nil, fn
        %{"path" => path} = mask ->
          case Clay.Projects.relative_path(project, path) do
            {:ok, rel} -> Map.put(mask, "path", rel)
            _ -> nil
          end

        _ ->
          nil
      end)

    if meta,
      do: write_json(object_path(project, id, "json"), Map.put(meta, "printability", saved))

    if ref = report["facet_mask"] do
      asset = check_asset(project, ref["path"])

      mask =
        if asset && asset["h"] == ref["h"], do: read_json(Path.join(project.dir, asset["path"]))

      publish_check(
        project,
        "printability",
        %{
          "objects" => [%{"id" => id, "h" => ref["mesh_h"]}],
          "facet_mask" => mask
        },
        Workpad.print_check(report),
        context
      )
    end

    release_check_assets(project, report)
    Chat.broadcast(Project.key(project), {:printability, :updated})
    {:ok, report}
  end

  @doc "Saved printability reports for the parts' current render keys."
  def printability_results(%Project{} = project) do
    with {:ok, scene} <- Scene.read(project) do
      for part <- scene.objects,
          %{"key" => key, "printability" => %{"issues" => issues} = report} <-
            [read_json(object_path(project, part.id, "json"))],
          is_binary(key) and is_list(issues),
          printability_matches?(%{"key" => key}, report),
          into: %{} do
        report =
          Map.update(report, "image", nil, &if(is_binary(&1), do: Path.join(project.dir, &1)))

        report =
          Map.update(report, "facet_mask", nil, &resolve_check_mask(project, &1))

        {part.id, {:ok, report}}
      end
    else
      _ -> %{}
    end
  end

  defp import_check_mask(project, %{"path" => path, "h" => h} = mask) do
    with %{"h" => ^h, "path" => relative} <- check_asset(project, path) do
      with {:ok, rel} <- Clay.Projects.relative_path(project, path),
           true <- String.starts_with?(rel, ".clay/out/printability/") do
        File.rm(path)
      end

      Map.put(mask, "path", Path.join(project.dir, relative))
    else
      _ -> nil
    end
  end

  defp import_check_mask(_project, _mask), do: nil

  defp resolve_check_mask(project, %{"path" => path, "h" => h} = mask) do
    with {:ok, file} <- Clay.Projects.safe_path(project, path),
         {:ok, bytes} <- File.read(file),
         true <- bytes_hash(bytes) == h,
         {:ok, relative} <- Clay.Projects.relative_path(project, file) do
      Map.put(mask, "path", Path.join(project.dir, relative))
    else
      _ -> nil
    end
  end

  defp resolve_check_mask(_project, _mask), do: nil

  defp printability_matches?(%{"key" => key}, %{"issues" => issues} = report)
       when is_binary(key) and is_list(issues) do
    Map.get(report, "render_key", key) == key and
      case report["rotate"] do
        nil -> true
        [rx, ry, rz] -> is_number(rx) and is_number(ry) and is_number(rz)
        _ -> false
      end
  end

  defp printability_matches?(_meta, _report), do: false

  defp print_rotation(part, [rx, ry, rz] = rotate)
       when is_number(rx) and is_number(ry) and is_number(rz) and rotate != [0, 0, 0],
       do: if(Clay.Laser.part?(part), do: [0, 0, 0], else: rotate)

  defp print_rotation(_part, _rotate), do: [0, 0, 0]

  defp check_printability(project, part, rotate) do
    cond do
      Clay.Laser.part?(part) -> Clay.Laser.check(project, part.id)
      rotate == [0, 0, 0] -> check_printed_part(project, part)
      true -> check_turned_part(project, part, rotate)
    end
  end

  defp check_turned_part(project, part, rotate), do: check_printed_part(project, part, rotate)

  defp check_printed_part(project, part, rotate \\ [0, 0, 0]) do
    with {:ok, stl} <- rendered_stl(project, part.id) do
      dir = Project.path(project, "out/printability/#{part.id}")
      File.mkdir_p!(dir)
      pose = if rotate == [0, 0, 0], do: [], else: ["--on-bed", "--rotate", Jason.encode!(rotate)]

      with {:ok, done} <-
             Cli.py(
               ["printability", "--mesh", stl, "--out-dir", dir] ++
                 pose ++
                 flex_boxes_arg(Clay.Mechanics.flex_boxes(project, part.id, rotate)),
               timeout: @timeout
             ) do
        {:ok, Map.drop(done, ["event", "elapsed_s"])}
      end
    end
  end

  @doc "The `--flex-boxes` argument for `clay-py printability`, or none."
  @spec flex_boxes_arg([[[float()]]]) :: [String.t()]
  def flex_boxes_arg([]), do: []
  def flex_boxes_arg(boxes), do: ["--flex-boxes", Jason.encode!(boxes)]

  defp part(scene, nil) do
    case Enum.find(scene.objects, &(&1.role == "part")) do
      nil -> {:error, "the scene has no part"}
      part -> {:ok, part}
    end
  end

  defp part(scene, id) do
    case Scene.get(scene, id) do
      nil ->
        {:error, "no object #{id}"}

      %Object{role: "volume"} = v ->
        {:error, "#{id} is a volume on #{Volume.of(scene, v)}: check #{Volume.of(scene, v)}"}

      o ->
        {:ok, o}
    end
  end

  defp rendered_stl(project, id) do
    stl = object_path(project, id, "stl")
    unless File.regular?(stl), do: render(project, views: false)
    if File.regular?(stl), do: {:ok, stl}, else: {:error, "#{id} doesn't render"}
  end

  ## Checked replay inputs

  @doc "An owned immutable copy of a measured artifact, or nil when it is unavailable."
  def check_asset(project, path) when is_binary(path) do
    rel = Path.relative_to(Path.expand(path, project.dir), project.dir)

    with {:ok, safe} <- Clay.Projects.safe_path(project, rel),
         {:ok, bytes} <- File.read(safe) do
      with {:ok, dest, h} <-
             Clay.Studio.ReelRetention.store_check(project, bytes, Path.extname(safe)) do
        %{
          "path" => Path.relative_to(dest, project.dir),
          "h" => h,
          "url" => check_url(project, dest, h)
        }
      else
        _ -> nil
      end
    else
      _ -> nil
    end
  end

  def check_asset(_project, _path), do: nil

  @doc "Resolved joint axes, origins and ranges from the actual checked scene."
  def replay_joints(project, scene, anchors) do
    Clay.Mechanics.Spec.build(project, scene, anchors, [sequence: false], %{})["joints"]
  end

  @doc "The checked motion definitions, including stationary objects and their ancestors."
  def replay_motion(scene, ids) do
    Map.new(ids, fn id -> {id, motion_chain(scene, id)} end)
  end

  defp motion_chain(_scene, nil), do: []

  defp motion_chain(scene, id) do
    object = Scene.get(scene, id)
    [%{"id" => id, "motion" => object.motion} | motion_chain(scene, object.parent)]
  end

  @doc "Capture the initiating check identity before a render or worker can outlive its turn."
  def check_context(project) do
    context = Workpad.studio_context(project)

    case {context, Process.get({Workpad, :studio_tool})} do
      {%{project_id: p, feed_id: f, turn_id: t},
       %{project_id: p, feed_id: f, turn_id: t, tool_call_id: call}} ->
        Map.put(context, :tool_call_id, call)

      _ ->
        context
    end
  end

  @doc "A completed check may update only its initiating turn and feed."
  def emit_check(project, origin, result) do
    case {origin, Workpad.studio_context(project)} do
      {%{project_id: p, feed_id: f, turn_id: t},
       %{project_id: p, feed_id: f, turn_id: t} = current} ->
        Workpad.studio_emit(%{origin | generation: current.generation}, :check, [], result)

      _ ->
        :ok
    end
  end

  @doc "Publish structured measured inputs outside the bounded cue envelope."
  def publish_check(project, kind, inputs, check \\ nil, context \\ :current) do
    data = Map.merge(inputs, %{"version" => 1, "kind" => kind, "state" => "measured"})

    data =
      case validate_check(project, data) do
        :ok ->
          data

        {:error, reason} ->
          %{
            "version" => 1,
            "kind" => kind,
            "state" => "unknown",
            "reason" => Atom.to_string(reason)
          }
      end

    stored = Clay.Studio.ReelRetention.store_check(project, Jason.encode!(data), ".json")

    {url, h, path} =
      case stored do
        {:ok, path, h} -> {check_url(project, path, h), h, path}
        _ -> {nil, nil, nil}
      end

    try do
      emit_check(project, if(context == :current, do: check_context(project), else: context), %{
        "kind" => kind,
        "state" => if(url, do: data["state"], else: "unknown"),
        "replay_url" => url,
        "h" => h,
        :check => if(url && data["state"] == "measured", do: check),
        :pictures => []
      })
    after
      # The one writer wait: the cue names this check, so its pin stays until
      # the writer has recorded the cue. The check names its inputs, which
      # keeps them once their own pins go.
      if path, do: Clay.Studio.ReelRetention.release_check(path)
      release_check_assets(project, inputs)
    end

    url
  end

  # Reports on disk own these assets, so render paths release without waiting
  # for the writer while they hold the render lock.
  defp release_check_assets(project, value),
    do: do_release_check_assets(project, value, &Clay.Studio.ReelRetention.release_pin/1)

  # Staged and adopted printability masks are already referenced by reports on
  # disk, so releasing their pins never needs the node-wide reel lock.
  defp release_staged_check_assets(project, value),
    do: do_release_check_assets(project, value, &Clay.Studio.ReelRetention.release_staged_pin/1)

  defp do_release_check_assets(project, value, release) when is_map(value) do
    for {key, child} <- value do
      if key == "path" and is_binary(child) do
        with {:ok, file} <- Clay.Projects.safe_path(project, child), do: release.(file)
      else
        do_release_check_assets(project, child, release)
      end
    end
  end

  defp do_release_check_assets(project, values, release) when is_list(values),
    do: Enum.each(values, &do_release_check_assets(project, &1, release))

  defp do_release_check_assets(_project, _value, _release), do: :ok

  @doc "Refuse stale geometry, changed poses, missing artifacts and a different print transform."
  def validate_check(project, data, expected \\ []) do
    with %{"state" => "measured", "objects" => [_ | _] = objects} <- data,
         true <- finite_data?(data),
         true <- Enum.all?(objects, &checked_object?(project, &1)),
         true <- check_shape?(project, data),
         true <- checked_joints?(project, data),
         true <- expected_mask?(data["facet_mask"], expected) do
      :ok
    else
      _ -> {:error, :unmeasured_or_stale}
    end
  rescue
    _ -> {:error, :unmeasured_or_stale}
  end

  defp checked_object?(project, %{"id" => id, "h" => h} = obj) when is_binary(id) do
    with true <- Regex.match?(~r/\A[a-z0-9_]+\z/, id),
         {:ok, bytes} <- File.read(stl_path(project, id)),
         true <- bytes_hash(bytes) == h,
         {:ok, scene} <- Scene.read(project),
         %{} <- Scene.get(scene, id) do
      anchors = Scene.cached_anchors(project)
      rest = Scene.world_matrix(scene, id, anchors, 0)
      frames = obj["frames"]
      copies = obj["copies"]

      (is_nil(frames) or
         (is_list(frames) and frames != [] and
            Enum.all?(frames, &rigid_matrix?/1) and close_numbers?(hd(frames), rest))) and
        (is_nil(copies) or
           (is_list(copies) and Enum.all?(copies, &rigid_matrix?/1) and
              close_numbers?(
                List.flatten(copies),
                List.flatten(Scene.instance_matrices(scene, id, anchors, 0))
              )))
    else
      _ -> false
    end
  end

  defp checked_object?(_project, _obj), do: false

  defp check_shape?(project, %{
         "kind" => "fit",
         "times" => times,
         "objects" => objects,
         "pairs" => pairs,
         "joints" => joints,
         "motion" => motion
       })
       when is_list(times) and is_list(pairs) and is_list(joints) do
    ids = Enum.map(objects, & &1["id"])

    scene = Scene.load(project)

    participants = Enum.filter(scene.objects, &(&1.role in ~w(part fixture context)))

    required_ids =
      fit_pairs(scene, participants) |> Enum.flat_map(&Tuple.to_list/1) |> Enum.uniq()

    Enum.sort(ids) == Enum.sort(required_ids) and data_motion?(scene, objects, motion) and
      times == Scene.sample_times(scene, ids, @samples) and
      times != [] and Enum.all?(times, &(is_number(&1) and &1 >= 0 and &1 <= 1)) and
      Enum.all?(Enum.chunk_every(times, 2, 1, :discard), fn [a, b] -> a < b end) and
      Enum.all?(
        objects,
        &(is_list(&1["frames"]) and
            length(&1["frames"]) == if(Scene.moving?(scene, &1["id"]), do: length(times), else: 1) and
            current_frames?(
              project,
              &1["id"],
              if(length(&1["frames"]) == 1, do: [hd(times)], else: times),
              &1["frames"]
            ))
      ) and
      Enum.all?(pairs, fn pair ->
        t = pair["worst_t"]
        frames = pair["worst_frames"]

        pair["other"] in ids and pair["part"] in ids and
          pair["status"] in ~w(ok tight interferes) and is_number(t) and
          t >= hd(times) and t <= List.last(times) and is_map(frames) and
          Enum.sort(Map.keys(frames)) == Enum.sort([pair["other"], pair["part"]]) and
          Enum.all?(Map.values(frames), &rigid_matrix?/1) and
          (pair["status"] != "interferes" or valid_check_asset?(project, pair["collision"]))
      end)
  end

  defp check_shape?(project, %{
         "kind" => "assembly",
         "objects" => objects,
         "joints" => joints,
         "frames" => frames,
         "sequence" => sequence,
         "motion" => motion
       }) do
    ids = Enum.map(objects, & &1["id"])

    scene = Scene.load(project)
    moving = for id <- ids, Scene.moving?(scene, id), do: id

    required_ids = Enum.map(Clay.Mechanics.Spec.participants(scene), & &1.id)

    Enum.sort(ids) == Enum.sort(required_ids) and data_motion?(scene, objects, motion) and
      is_list(joints) and is_map(frames) and Enum.sort(Map.keys(frames)) == Enum.sort(moving) and
      Enum.all?(objects, &(is_list(&1["copies"]) and &1["copies"] != [])) and
      Enum.all?(frames, fn {id, f} ->
        id in ids and f["times"] == Scene.sample_times(scene, id, @samples) and
          is_list(f["times"]) and is_list(f["matrices"]) and
          f["times"] != [] and length(f["times"]) == length(f["matrices"]) and
          Enum.all?(f["times"], &(is_number(&1) and &1 >= 0 and &1 <= 1)) and
          Enum.all?(f["matrices"], &rigid_matrix?/1) and
          current_frames?(project, id, f["times"], f["matrices"])
      end) and (is_nil(sequence) or is_map(sequence))
  end

  defp check_shape?(_project, %{
         "kind" => "printability",
         "objects" => [obj],
         "facet_mask" => mask
       })
       when is_map(mask) do
    count = mask["facet_count"]
    facets = mask["facets"]
    normals = mask["normals"]
    angles = mask["angles_deg"]

    mask["mesh_h"] == obj["h"] and is_integer(count) and count > 0 and
      rigid_matrix?(mask["print_transform"]) and vector?(mask["rotate"], 3) and
      matching_rotation?(mask) and
      is_number(mask["max_overhang_deg"]) and is_list(facets) and is_list(normals) and
      is_list(angles) and length(facets) == length(normals) and length(facets) == length(angles) and
      Enum.uniq(facets) == facets and
      Enum.all?(facets, &(is_integer(&1) and &1 >= 0 and &1 < count)) and
      Enum.all?(Enum.zip(normals, angles), fn {n, a} ->
        vector?(n, 3) and abs(Enum.sum(Enum.map(n, &(&1 * &1))) - 1) < 0.00001 and
          is_number(a) and a >= 0 and a <= 90 and
          abs(:math.sin(a * :math.pi() / 180) + Enum.at(n, 2)) < 0.00001
      end)
  end

  defp check_shape?(_project, _data), do: false

  defp current_frames?(project, id, times, frames) do
    scene = Scene.load(project)
    anchors = Scene.cached_anchors(project)

    Enum.all?(Enum.zip(times, frames), fn {t, m} ->
      close_numbers?(m, Scene.world_matrix(scene, id, anchors, t))
    end)
  end

  defp data_motion?(scene, objects, motion),
    do: motion == replay_motion(scene, Enum.map(objects, & &1["id"]))

  defp checked_joints?(project, %{"joints" => joints}) do
    scene = Scene.load(project)
    joints == replay_joints(project, scene, Scene.cached_anchors(project))
  end

  defp checked_joints?(_project, %{"kind" => "printability"}), do: true
  defp checked_joints?(_project, _data), do: false

  defp matching_rotation?(mask) do
    turn = Clay.Scene.Math.from_transform(%{"rotate" => mask["rotate"]})
    indices = [0, 1, 2, 4, 5, 6, 8, 9, 10]

    close_numbers?(
      Enum.map(indices, &Enum.at(turn, &1)),
      Enum.map(indices, &Enum.at(mask["print_transform"], &1))
    )
  end

  defp expected_mask?(nil, expected), do: expected == []

  defp expected_mask?(mask, expected) do
    Enum.all?(expected, fn
      {:rotate, rotate} -> close_numbers?(mask["rotate"], rotate)
      {:print_transform, matrix} -> close_numbers?(mask["print_transform"], matrix)
      _ -> false
    end)
  end

  defp check_url(%{area: %{id: id}} = project, path, h) do
    String.replace_prefix(
      file_url(project, path, h),
      "/files/#{Project.key(project)}/",
      "/files/#{Project.screen_key(project)}/.clay/drafts/#{id}/"
    )
  end

  defp check_url(project, path, h), do: file_url(project, path, h)

  defp valid_check_asset?(project, %{"path" => path, "h" => h, "url" => url}) do
    with {:ok, safe} <- Clay.Projects.safe_path(project, path),
         {:ok, bytes} <- File.read(safe),
         do: bytes_hash(bytes) == h and url == check_url(project, safe, h),
         else: (_ -> false)
  end

  defp valid_check_asset?(_project, _asset), do: false

  defp finite_data?(n) when is_number(n), do: abs(n) <= 1.0e100
  defp finite_data?(m) when is_map(m), do: Enum.all?(Map.values(m), &finite_data?/1)
  defp finite_data?(l) when is_list(l), do: Enum.all?(l, &finite_data?/1)
  defp finite_data?(v), do: is_binary(v) or is_boolean(v) or is_nil(v)
  defp vector?(v, n), do: is_list(v) and length(v) == n and Enum.all?(v, &is_number/1)

  defp rigid_matrix?(m) do
    if vector?(m, 16) and finite_data?(m) do
      try do
        inverse = Clay.Scene.Math.invert(m)
        transpose_rotation = for r <- 0..2, c <- 0..2, do: Enum.at(m, 4 * c + r)
        inverse_rotation = for r <- 0..2, c <- 0..2, do: Enum.at(inverse, 4 * r + c)

        close_numbers?(transpose_rotation, inverse_rotation) and
          close_numbers?(Enum.drop(m, 12), [0, 0, 0, 1])
      rescue
        ArgumentError -> false
      end
    else
      false
    end
  end

  defp close_numbers?(a, b) when is_list(a) and is_list(b),
    do:
      length(a) == length(b) and
        Enum.all?(Enum.zip(a, b), fn {x, y} ->
          is_number(x) and is_number(y) and abs(x - y) < 0.000001
        end)

  defp close_numbers?(_a, _b), do: false
  defp bytes_hash(bytes), do: Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

  ## Helpers

  # The sweep's own code and its libraries (uv.lock pins manifold3d) are in a
  # negative's key, so a fix to either replaces stale negatives.
  defp sweep_code do
    py = Application.fetch_env!(:clay, :py_project)

    for file <- ["src/clay_py/negative.py", "uv.lock"] do
      with {:ok, code} <- File.read(Path.join(py, file)),
           do: :crypto.hash(:sha256, code),
           else: (_ -> nil)
    end
  end

  @doc "Where object `id`'s last good STL lives, in its own frame."
  def stl_path(%Project{} = project, id), do: object_path(project, id, "stl")

  defp object_path(project, id, ext), do: Project.path(project, "out/objects/#{id}.#{ext}")

  defp file_url(project, abs, version),
    do: Clay.Downloads.fetch_url(project, Path.relative_to(abs, project.dir), version)

  defp read_json(path) do
    with {:ok, body} <- File.read(path),
         {:ok, %{} = map} <- Jason.decode(body),
         do: map,
         else: (_ -> nil)
  end

  defp write_json(path, map) do
    File.mkdir_p!(Path.dirname(path))
    tmp = "#{path}.#{System.unique_integer([:positive])}.tmp"
    File.write!(tmp, Jason.encode_to_iodata!(map))
    File.rename!(tmp, path)
  end

  defp hash(term),
    do:
      :crypto.hash(:sha256, :erlang.term_to_binary(term, [:deterministic]))
      |> Base.encode16(case: :lower)

  defp short(key), do: binary_part(key, 0, 12)

  defp round_matrix(m), do: Enum.map(m, &(Float.round(&1 * 1.0, 6) + 0.0))

  # Runs `fun` on each item, 4 at a time. A crash or a timeout becomes that item's `{:error, msg}`.
  defp async(items, fun) do
    items
    |> Task.async_stream(
      fn item ->
        result =
          try do
            fun.(item)
          rescue
            e ->
              Logger.error(Exception.format(:error, e, __STACKTRACE__))
              {:error, Exception.message(e)}
          end

        {item, result}
      end,
      ordered: false,
      zip_input_on_exit: true,
      max_concurrency: @concurrency,
      timeout: @timeout,
      on_timeout: :kill_task
    )
    |> Stream.map(fn
      {:ok, result} -> result
      {:exit, {item, reason}} -> {item, {:error, "stopped: #{inspect(reason)}"}}
    end)
  end

  # One render per project at a time, waiting until `deadline` (nil waits on).
  # A holder that asks again just runs `fun`: a nested `:global.trans` on the
  # same id would release the lock when the inner call returns.
  defp locked(project, fun, deadline \\ nil) do
    held = {__MODULE__, :render_lock, project.dir}

    if Process.get(held) do
      fun.()
    else
      acquire(project, held, fun, deadline)
    end
  end

  defp acquire(project, held, fun, deadline) do
    holding = fn ->
      Process.put(held, true)

      try do
        fun.()
      after
        Process.delete(held)
      end
    end

    case :global.trans({{__MODULE__, project.dir}, self()}, holding, [node()], 0) do
      :aborted ->
        remaining = if deadline, do: deadline - System.monotonic_time(:millisecond), else: 50

        if remaining <= 0 do
          {:error, :render_busy}
        else
          Process.sleep(min(50, remaining))
          acquire(project, held, fun, deadline)
        end

      result ->
        result
    end
  end
end
