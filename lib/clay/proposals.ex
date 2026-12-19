defmodule Clay.Proposals do
  @moduledoc "Independent project copies for comparing agents on the same request."
  require Logger
  import Ecto.Query
  alias Clay.{Chat, History, Project, Projects, Repo}
  alias Clay.Accounts.Scope
  alias Clay.Agent.Backend
  alias Clay.Projects.Record
  alias Clay.Proposals.{Files, Metrics, MixedPick, Outcome, Proposal, Queue, Readiness, Round}
  alias Clay.Workpad.Drafts

  @type pick :: %{backend: String.t(), model: String.t() | nil, effort: String.t() | nil}
  @metrics ~w(started_at finished_at first_picture_seconds minutes tool_calls cost_usd tokens payer plan pricing_basis parts render_ok checks summary)
  @first_run_metrics ~w(minutes cost_usd tokens tool_calls payer plan pricing_basis finished_at)
  # proposal_checks runs two jobs at a time. A contender's agent waits for its
  # startup render (priority 0), so that render goes ahead of any check job
  # still waiting for a slot.
  @check_priority 1

  def enabled?, do: not Clay.Hosted.enabled?() and not Clay.Local.enabled?()

  @spec lineup_options(Project.t()) :: [map()]
  def lineup_options(project) do
    for backend <- Backend.names() do
      models = catalog(:models, [backend], [])
      choice = catalog(:choice, [project, backend], %{model: nil, effort: nil})

      reason =
        if enabled?(), do: Readiness.reason(backend), else: "Compare needs Clay running on a Mac"

      %{
        backend: backend,
        label: backend_label(backend),
        ready?: is_nil(reason),
        reason: reason,
        models: models,
        default: resolve_choice(project, Map.put(choice, :backend, backend))
      }
    end
  end

  @spec default_lineup(Project.t()) :: [pick()]
  def default_lineup(project) do
    project
    |> lineup_options()
    |> Enum.filter(& &1.ready?)
    |> Enum.take(4)
    |> Enum.map(& &1.default)
  end

  @doc "Creates a round. Set `dispatch: false` to persist copies without starting checks or agents."
  @spec start(Project.t(), String.t(), [pick()], [Path.t()], keyword()) ::
          {:ok, Round.t()} | {:error, String.t()}
  def start(project, request, lineup, images \\ [], opts \\ []) do
    with :ok <- validate_start(project, request, lineup, images),
         :ok <- parent_idle(project) do
      # Out of the caller, so a closed page still gets its round and the ends.
      task =
        Task.Supervisor.async_nolink(Clay.TaskSup, fn ->
          with {:ok, round} <- start_round(project, request, lineup, images, opts) do
            end_finished(project, round.id)
            {:ok, round}
          end
        end)

      Task.await(task, :infinity)
    end
  end

  # A new round ends the finished rounds before it. Rounds still running stay
  # open beside it, and stop/2 leaves a round being picked alone.
  defp end_finished(project, id) do
    for r <- Repo.all(from r in open_rounds(project.id), where: r.id != ^id, preload: :proposals),
        not Enum.any?(r.proposals, &(&1.state in [:queued, :running])),
        do: stop(project, r.id)
  end

  defp start_round(project, request, lineup, images, opts) do
    Projects.in_directory(project, fn current ->
      with {:ok, images} <- image_paths(current, images) do
        notify_step(opts, :saving)

        History.hold(
          current,
          "user",
          fn save ->
            Clay.Assembly.while_idle(
              current,
              fn ->
                :global.trans({{Clay.Scene, current.dir}, self()}, fn ->
                  # Checked again here: a turn can start while Main's render is awaited.
                  with :ok <- parent_idle(current),
                       {:ok, revision} <- saved_revision(current, save.("Before comparing")) do
                    create_round(current, request, lineup, images, revision, opts)
                  end
                end)
              end,
              Application.get_env(:clay, :proposal_render_wait_ms, 30_000)
            )
            |> case do
              {:error, :render_busy} ->
                {:error, "Your design is still rendering. Try Compare again when it finishes."}

              result ->
                result
            end
          end,
          allow_empty: true
        )
      end
    end)
  end

  defp notify_step(opts, step) do
    if is_function(opts[:on_step], 1), do: opts[:on_step].(step)
    :ok
  end

  defp create_round(project, request, lineup, images, revision, opts) do
    id = Ecto.UUID.generate()
    lineup = Enum.map(lineup, &resolve_choice(project, &1))

    with {:ok, object_hashes} <- Clay.Workpad.Drafts.Copy.project_hashes(project),
         {:ok, base} <- Projects.safe_path(project, ".clay/proposals"),
         :ok <- File.mkdir_p(base) do
      root = Path.join(base, String.slice(id, 0, 12))

      with :ok <- File.mkdir(root) do
        persist_round(project, id, root, request, lineup, images, object_hashes, revision, opts)
      else
        _ -> {:error, "Could not reserve a folder for this comparison"}
      end
    else
      {:error, message} when is_binary(message) -> {:error, message}
      _ -> {:error, "Could not create a safe proposal folder"}
    end
  end

  @doc false
  def resolve_choice(project, choice) do
    project = %{project | agent_settings: choice_settings(%{}, choice)}

    effective =
      Clay.Agent.Catalog.effective_choice(
        project,
        choice.backend,
        project.agent_sessions[choice.backend]
      )

    # Preserve an explicit model untouched; only resolve Default (`nil`).
    %{choice | model: choice.model || effective.model, effort: choice.effort || effective.effort}
  end

  defp persist_round(project, id, root, request, lineup, images, object_hashes, revision, opts) do
    notify_step(opts, :copying)
    # File copies can wait on the disk. Plan once and copy contender folders in
    # parallel, outside the database transaction.
    plan = Files.plan(project, images)

    forks =
      lineup
      |> Enum.with_index()
      |> Task.async_stream(
        fn {choice, n} -> prepare_fork(project, root, id, n, choice, images, plan) end,
        max_concurrency: max(length(lineup), 1),
        ordered: true,
        timeout: :infinity
      )
      |> Enum.map(fn
        {:ok, fork} -> fork
        {:exit, reason} -> exit(reason)
      end)

    file_hashes = Drafts.main_hashes(project)
    dispatch? = Keyword.get(opts, :dispatch, true)

    initial_metrics =
      Map.new(@metrics, &{&1, nil})
      |> then(&if(dispatch?, do: Map.put(&1, "setup", "preparing"), else: &1))

    result =
      Repo.transact(fn ->
        Repo.insert!(%Round{
          id: id,
          project_id: project.id,
          request: String.trim(request),
          images: images,
          baseline: %{"files" => file_hashes, "objects" => object_hashes, "revision" => revision}
        })

        for {fork, choice} <- Enum.zip(forks, lineup) do
          record =
            struct(
              Record,
              Map.take(Map.from_struct(fork), [
                :id,
                :tenant_id,
                :parent_id,
                :dir,
                :slug,
                :agent_backend,
                :agent_sessions,
                :agent_settings
              ])
            )

          Repo.insert!(record)

          Repo.insert!(%Proposal{
            round_id: id,
            project_id: fork.id,
            backend: choice.backend,
            model: choice.model,
            effort: choice.effort,
            metrics: initial_metrics
          })
        end

        {:ok, Chat.insert(project, [{:round, [round_id: id]}])}
      end)

    case result do
      {:ok, entries} ->
        Chat.announce(project, entries)
        changed(project.id, id)
        round = round(project, id)

        if dispatch? do
          Clay.Agent.Namer.name(project, Backend.for(project.agent_backend), request)

          wait = startup_wait()

          Enum.each(round.proposals, fn p ->
            {:ok, starter} = dispatch(p, wait)
            startup_render(p, starter)
          end)
        end

        {:ok, round}

      {:error, _} ->
        File.rm_rf(root)
        {:error, "Could not create the proposal copies"}
    end
  rescue
    error ->
      File.rm_rf(root)
      {:error, "Could not create the proposals: #{Exception.message(error)}"}
  end

  @doc false
  def saved_revision(_project, {:ok, entry}), do: {:ok, entry["n"]}
  def saved_revision(project, :unchanged), do: {:ok, hd(History.list(project))["n"]}
  def saved_revision(_project, error), do: error

  defp pickable_source?(p) do
    (p.state in [:done, :stopped, :failed] and p.project) &&
      Enum.any?(Clay.Scene.load(p.project).objects, &(&1.role == "part"))
  end

  defp image_paths(project, images) do
    Enum.reduce_while(images, {:ok, []}, fn image, {:ok, paths} ->
      with {:ok, file} <- Projects.safe_path(project, image),
           true <- File.regular?(file),
           {:ok, rel} <- Projects.relative_path(project, file),
           false <-
             String.starts_with?(rel, [".clay/proposals/", ".clay/drafts/", ".clay/history/"]) do
        {:cont, {:ok, paths ++ [rel]}}
      else
        _ -> {:halt, {:error, "An attached image is missing or outside this project's inputs"}}
      end
    end)
  end

  @spec round(Project.t(), String.t()) :: Round.t() | nil
  def round(%Project{id: nil}, _id), do: nil

  def round(project, id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %Round{} = round <- Repo.get_by(Round, id: id, project_id: project.id) do
      load(round)
    else
      _ -> nil
    end
  end

  @spec rounds(Project.t()) :: [Round.t()]
  def rounds(%Project{id: nil}), do: []

  def rounds(project) do
    Repo.all(from r in Round, where: r.project_id == ^project.id, order_by: [desc: r.inserted_at])
    |> Enum.map(&load/1)
  end

  @doc """
  Loads the newest `limit` comparison rounds for a tenant in a single query
  without walking every project in the workspace or loading proposal fork
  directories. Returns `[%{id, project, round, undone?}]`.
  """
  @spec recent_rounds(Scope.t(), pos_integer()) :: [map()]
  def recent_rounds(%Scope{} = scope, limit \\ 40) do
    proposals_query = from(p in Proposal, order_by: [asc: p.inserted_at, asc: p.id])

    rows =
      Repo.all(
        from r in Round,
          join: rec in Record,
          on: rec.id == r.project_id,
          where: rec.tenant_id == ^scope.tenant_id,
          order_by: [desc: r.inserted_at, desc: r.id],
          limit: ^limit,
          preload: [proposals: ^proposals_query],
          select: {r, rec.id}
      )

    projects_by_id =
      rows
      |> Enum.map(&elem(&1, 1))
      |> Enum.uniq()
      |> Enum.reduce(%{}, fn project_id, acc ->
        case Projects.get(scope, project_id) do
          {:ok, project} -> Map.put(acc, project_id, project)
          _ -> acc
        end
      end)

    for {round, project_id} <- rows,
        project = Map.get(projects_by_id, project_id),
        not is_nil(project) do
      %{
        id: round.id,
        project: project,
        round: round,
        undone?: pick_undone?(project, round)
      }
    end
  end

  @doc "Whether the project has a round nobody has picked, stopped or swept."
  @spec open_round?(Project.t()) :: boolean
  def open_round?(%Project{parent_id: nil, id: id}) when not is_nil(id),
    do: Repo.exists?(open_rounds(id))

  def open_round?(_project), do: false

  @doc """
  How many open rounds, across every project, still have a contender queued
  or running. `bin/clay update` waits for them.
  """
  @spec running_rounds() :: non_neg_integer()
  def running_rounds do
    Repo.one(
      from r in Round,
        join: p in assoc(r, :proposals),
        where:
          is_nil(r.picked_at) and is_nil(r.cancelled_at) and is_nil(r.swept_at) and
            p.state in [:queued, :running],
        select: count(r.id, :distinct)
    )
  end

  defp open_rounds(project_id) do
    from r in Round,
      where:
        r.project_id == ^project_id and is_nil(r.picked_at) and is_nil(r.cancelled_at) and
          is_nil(r.swept_at)
  end

  @spec latest_open_round(Project.t()) :: Round.t() | nil
  def latest_open_round(%Project{id: nil}), do: nil

  def latest_open_round(project) do
    Repo.one(from r in open_rounds(project.id), order_by: [desc: r.inserted_at], limit: 1)
    |> case do
      nil -> nil
      round -> load(round)
    end
  end

  @doc """
  Stops the round and its running proposals. A round being picked, picked or
  saved is left alone, checked in the same update that stops the round. That
  update takes the lock a pick holds from its first read of the round until it
  records the pick, and gives up while a pick holds it, so a pick under way is
  never stopped. A stopped round can be stopped again.
  It answers `{:error, :busy}` while a pick holds the project's lock and
  `{:error, :closed}` once the round is picking, picked or saved.
  """
  @spec stop(Project.t(), String.t()) :: :ok | {:error, :busy | :closed}
  def stop(project, id) do
    now = DateTime.utc_now()

    with %Round{} = r <- round(project, id),
         {1, _} <-
           :global.trans(
             {{__MODULE__, project.id}, self()},
             fn ->
               Repo.update_all(stoppable(r.id), set: [cancelled_at: now, updated_at: now])
             end,
             [node()],
             0
           ) do
      Enum.each(r.proposals, &stop_proposal(project, &1.id))
      changed(project.id, id)
      :ok
    else
      nil -> :ok
      :aborted -> {:error, :busy}
      {0, _} -> {:error, :closed}
    end
  end

  defp stoppable(id) do
    from r in Round,
      where:
        r.id == ^id and is_nil(r.picked_at) and is_nil(r.swept_at) and
          (is_nil(r.pick_state) or r.pick_state != "picking")
  end

  @spec stop_proposal(Project.t(), String.t()) :: :ok
  def stop_proposal(project, id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %Proposal{} = p <-
           Repo.one(
             from p in Proposal,
               join: r in Round,
               on: r.id == p.round_id,
               where: p.id == ^id and r.project_id == ^project.id
           ),
         true <- p.state in [:queued, :running] do
      :global.trans({{__MODULE__, p.project_id}, self()}, fn ->
        p = Repo.get!(Proposal, p.id)

        if p.state in [:queued, :running] do
          Clay.Agent.stop_turn(p.project_id)

          if idle?(p.project_id) do
            fresh = Repo.get!(Proposal, p.id)
            Repo.update!(Ecto.Changeset.change(fresh, state: :stopped))
          end

          if p.state == :queued, do: Queue.release(p.project_id)
          changed(project.id, p.round_id)
        end
      end)
    end

    :ok
  end

  @spec pick_async(Project.t(), String.t(), String.t(), keyword()) :: :ok | {:error, String.t()}
  def pick_async(project, round_id, proposal_id, opts \\ []) do
    with {:ok, r} <- claim_pick(project, round_id, proposal_id, opts),
         {:ok, _pid} <-
           Task.Supervisor.start_child(Clay.TaskSup, fn ->
             Queue.watch_pick(self(), r.id)
             perform_pick(project, r.id)
           end) do
      :ok
    else
      {:error, reason} -> {:error, reason}
    end
  end

  @spec pick(Project.t(), String.t(), String.t(), keyword()) ::
          {:ok, Round.t()} | {:error, String.t()}
  def pick(project, round_id, proposal_id, opts \\ []) do
    with {:ok, r} <- claim_pick(project, round_id, proposal_id, opts) do
      task =
        Task.Supervisor.async_nolink(Clay.TaskSup, fn ->
          Queue.watch_pick(self(), r.id)
          perform_pick(project, r.id)
        end)

      Task.await(task, :infinity)
    end
  end

  @doc """
  Plans a partial/mixed Take. Required additions must be confirmed by the caller.
  `replace: ids` takes those parts although Main also changed them.
  """
  def preview_mixed(project, round_id, choices, opts \\ []) do
    with true <- enabled?() || {:error, "Compare needs Clay running on a Mac"},
         %Round{} = r <- round(project, round_id) || {:error, "No comparison with that id"} do
      MixedPick.preview(Projects.get!(project.id), r, choices, opts)
    end
  end

  @doc "Lands a confirmed immutable mixed plan in one recoverable History edit."
  def pick_mixed(project, round_id, %Clay.Proposals.MixedPlan{} = plan, opts \\ []) do
    with {:ok, _} <- claim_mixed(project, round_id, plan, opts) do
      Queue.watch_pick(self(), round_id)
      perform_mixed(project, round_id, plan, opts)
    end
  end

  @doc "Accepts a mixed Take independently of the page, before preparation starts."
  def pick_mixed_async(project, round_id, %Clay.Proposals.MixedPlan{} = plan, opts \\ []) do
    with {:ok, r} <- claim_mixed(project, round_id, plan, opts) do
      case Task.Supervisor.start_child(Clay.TaskSup, fn ->
             Queue.watch_pick(self(), r.id)
             perform_mixed(project, r.id, plan, opts)
           end) do
        {:ok, _pid} -> :ok
        {:error, _} -> fail_pick(r, "Could not start Take. Your design is unchanged. Try again.")
      end
    end
  end

  defp claim_mixed(project, round_id, plan, opts) do
    result =
      :global.trans(
        {{__MODULE__, project.id}, self()},
        fn ->
          parent = Projects.get!(project.id)

          with true <- enabled?() || {:error, "Compare needs Clay running on a Mac"},
               %Round{} = r <- round(parent, round_id) || {:error, "No comparison with that id"},
               true <- plan.round_id == r.id || {:error, "Preview this comparison again"},
               true <-
                 Enum.sort(Keyword.get(opts, :confirmed_required, [])) == plan.required ||
                   {:error, "Confirm the required additions before taking parts"},
               :ok <- MixedPick.revalidate(parent, r, plan),
               true <-
                 Enum.all?(plan_projects(parent, plan), &idle?(&1.id)) ||
                   {:error, "Wait for the current turns to finish before taking parts"},
               {:ok, pending} <- persist_mixed(parent, r, plan) do
            changed(parent.id, r.id)
            {:ok, pending}
          end
        end,
        [node()],
        0
      )

    if result == :aborted, do: {:error, "This comparison is already picking"}, else: result
  end

  # Main and every contender a mixed Take copies from.
  defp plan_projects(parent, plan),
    do: [parent | Enum.map(Map.values(plan.sources), & &1.project)]

  # The pending claim changes the round generation. Revalidate the preview against
  # its saved verdict while retaining current cancellation, fork and file guards.
  defp mixed_previous(parent, round_id, plan) do
    with %Round{pick_state: "picking"} = r <- round(parent, round_id),
         true <- r.pick_data["plan_token"] == plan.token,
         previous when is_map(previous) <- r.pick_data["previous"] do
      {:ok, %{r | pick_state: previous["pick_state"], pick_data: previous["pick_data"]}}
    else
      _ -> {:error, "The comparison verdict changed. Preview Take again."}
    end
  end

  defp perform_mixed(project, round_id, plan, opts) do
    result =
      :global.trans(
        {{__MODULE__, project.id}, self()},
        fn ->
          parent = Projects.get!(project.id)

          with true <- enabled?() || {:error, "Compare needs Clay running on a Mac"},
               {:ok, r} <- mixed_previous(parent, round_id, plan),
               true <- plan.round_id == r.id || {:error, "Preview this comparison again"},
               true <-
                 Enum.sort(Keyword.get(opts, :confirmed_required, [])) == plan.required ||
                   {:error, "Confirm the required additions before taking parts"},
               true <-
                 Enum.all?(plan_projects(parent, plan), &quiet?(&1.id)) ||
                   {:error, "Wait for the current turns to finish before taking parts"} do
            History.hold(
              parent,
              "user",
              fn save ->
                MixedPick.locked(
                  plan_projects(parent, plan),
                  fn ->
                    with {:ok, current} <- mixed_previous(parent, r.id, plan),
                         :ok <- MixedPick.revalidate(parent, current, plan),
                         :ok <- mixed_boundary(opts, :before_prepare),
                         {:ok, prepared} <- MixedPick.prepare(parent, r, plan),
                         {:ok, current} <- mixed_previous(parent, r.id, plan),
                         :ok <- MixedPick.revalidate(parent, current, plan),
                         true <-
                           Enum.all?(plan_projects(parent, plan), &quiet?(&1.id)) ||
                             {:error,
                              "A turn started while Take was being prepared. Try again when it finishes"},
                         {:ok, revision} <- saved_revision(parent, save.("Before taking parts")),
                         :ok <- prepare_mixed(r, plan, prepared),
                         :ok <-
                           Clay.Proposals.PickJournal.run(
                             parent,
                             prepared,
                             revision,
                             save,
                             fn data ->
                               fresh = Repo.get!(Round, r.id)

                               Repo.update!(
                                 Ecto.Changeset.change(fresh,
                                   pick_data: Map.merge(fresh.pick_data, data)
                                 )
                               )

                               :ok
                             end,
                             fn before -> commit_pick(parent, r.id, nil, before) end,
                             Keyword.take(opts, [:boundary])
                           ) do
                      Drafts.save_main(parent)
                      changed(parent.id, r.id)
                      {:ok, round(parent, r.id)}
                    end
                  end
                )
              end,
              allow_empty: true
            )
          end
        end,
        [node()],
        0
      )

    case result do
      :aborted ->
        {:error, "This comparison is already picking"}

      {:ok, r} ->
        Enum.each(r.proposals, &stop_proposal(project, &1.id))
        render_pick(project)
        {:ok, r}

      {:error, reason} = error ->
        if r = round(project, round_id) do
          if r.pick_state == "picking" and r.pick_data["plan_token"] == plan.token,
            do: fail_pick(r, reason)
        end

        error
    end
  rescue
    error ->
      if r = round(project, round_id) do
        if r.pick_data["plan_token"] == plan.token,
          do: fail_pick(r, "Could not take parts: #{Exception.message(error)}")
      end

      {:error, "Could not take parts: #{Exception.message(error)}"}
  after
    # Runs after the commit or fail_pick, so the round no longer reads picking.
    if r = round(project, round_id), do: wake_round(project, r), else: wake_parent(project)
  end

  defp mixed_boundary(opts, point) do
    if callback = opts[:boundary], do: callback.(point)
    :ok
  end

  defp prepare_mixed(r, plan, prepared) do
    result =
      Repo.transaction(fn ->
        fresh = Repo.one!(from row in Round, where: row.id == ^r.id, lock: "FOR UPDATE")
        previous = fresh.pick_data["previous"] || %{}
        fields = [:baseline, :picked_at, :cancelled_at, :swept_at]

        if fresh.pick_state != "picking" or fresh.pick_data["plan_token"] != plan.token or
             previous["pick_state"] != r.pick_state or previous["pick_data"] != r.pick_data or
             Map.take(fresh, fields) != Map.take(r, fields),
           do: Repo.rollback("The comparison verdict changed. Preview Take again.")

        Repo.update!(
          Ecto.Changeset.change(fresh,
            pick_data:
              Map.merge(fresh.pick_data, %{
                "parts" => prepared.provenance,
                "notices" => prepared.report.notices,
                "advice" => prepared.advice
              })
          )
        )
      end)

    case result do
      {:ok, _} -> :ok
      {:error, _} = error -> error
    end
  end

  defp persist_mixed(parent, r, plan) do
    Repo.transaction(fn ->
      fresh = Repo.one!(from row in Round, where: row.id == ^r.id, lock: "FOR UPDATE")

      if Map.take(fresh, [
           :baseline,
           :pick_data,
           :pick_state,
           :picked_at,
           :cancelled_at,
           :swept_at
         ]) !=
           Map.take(r, [:baseline, :pick_data, :pick_state, :picked_at, :cancelled_at, :swept_at]),
         do: Repo.rollback("The comparison verdict changed. Preview Take again.")

      data = %{
        "kind" => MixedPick.verdict(plan),
        "choices" => plan.choices,
        "plan_token" => plan.token,
        "replaced" => plan.replace,
        "expected_objects" => plan.main.objects,
        "base_revision" =>
          if(pick_undone?(parent, r), do: nil, else: r.pick_data["base_revision"]),
        "switch_agent" => false,
        "previous" => %{
          "pick_state" => r.pick_state,
          "pick_data" => r.pick_data,
          "picked_at" => if(r.picked_at, do: DateTime.to_iso8601(r.picked_at)),
          "picked_proposal_id" => r.picked_proposal_id,
          "before_revision" => r.before_revision
        }
      }

      Repo.update!(
        Ecto.Changeset.change(fresh, pick_state: "picking", pick_error: nil, pick_data: data)
      )
    end)
  end

  defp claim_pick(project, round_id, proposal_id, opts) do
    with true <- enabled?() || {:error, "Compare needs Clay running on a Mac"},
         true <- Keyword.keyword?(opts) || {:error, "Pick options must be a keyword list"},
         switch? = Keyword.get(opts, :switch_agent, true),
         true <- is_boolean(switch?) || {:error, "Choose whether to switch agents"} do
      result =
        :global.trans(
          {{__MODULE__, project.id}, self()},
          fn ->
            with %Round{} = r <-
                   round(project, round_id) || {:error, "No comparison with that id"},
                 true <-
                   r.pick_state != "picking" || {:error, "This comparison is already picking"},
                 %Proposal{} = p <-
                   Enum.find(r.proposals, &(&1.id == proposal_id)) ||
                     {:error, "No proposal with that id"},
                 true <-
                   idle?(project.id) ||
                     {:error, "Wait for your project's current turn to finish before picking"},
                 true <-
                   idle?(p.project_id) ||
                     {:error, "Wait for the proposal's current turn to finish"},
                 p = maybe_land_before_pick(r, p),
                 true <-
                   pickable_source?(p) ||
                     {:error, "This proposal has no finished changes in Main to pick"},
                 parent = Projects.get!(project.id),
                 {:ok, pick_options} <- replacement_options(parent, r, p),
                 {:ok, _} <-
                   Clay.Workpad.Drafts.Copy.preview_project(
                     p.project,
                     parent,
                     pick_options[:baseline],
                     pick_options
                   ) do
              r =
                Repo.update!(
                  Ecto.Changeset.change(r,
                    pick_state: "picking",
                    pick_error: nil,
                    pick_data:
                      r.pick_data
                      |> Map.take(
                        ~w(base_revision base_objects merge_baseline after_objects before_objects)
                      )
                      |> Map.merge(%{
                        "proposal_id" => p.id,
                        "switch_agent" => switch?,
                        "expected_objects" => pick_options[:expected_objects],
                        "restore_revision" => pick_options[:restore_revision],
                        "base_revision" => pick_options[:restore_revision],
                        "base_objects" =>
                          if(pick_options[:restore_revision],
                            do: r.pick_data["base_objects"],
                            else: pick_options[:expected_objects]
                          ),
                        "merge_baseline" => pick_options[:baseline]
                      })
                  )
                )

              changed(project.id, r.id)
              {:ok, r}
            else
              {:error, reason} ->
                record_pick_refusal(project, round_id, reason)
                {:error, reason}

              _ ->
                {:error, "Could not pick this proposal"}
            end
          end,
          [node()],
          0
        )

      if result == :aborted, do: {:error, "This comparison is already picking"}, else: result
    end
  end

  defp replacement_options(parent, r, proposal) do
    with {:ok, current} <- Clay.Workpad.Drafts.Copy.project_hashes(parent) do
      before = r.pick_data["before_objects"] || %{}
      after_pick = r.pick_data["after_objects"] || %{}
      baseline = r.pick_data["merge_baseline"] || r.baseline["objects"] || %{}

      cond do
        r.picked_proposal_id == proposal.id and current == r.pick_data["after_objects"] ->
          {:error, "This proposal is already in Main"}

        is_nil(r.picked_at) ->
          {:ok, [expected_objects: current, baseline: baseline]}

        current in [r.pick_data["after_objects"], r.pick_data["before_objects"]] ->
          {:ok,
           [
             expected_objects: current,
             restore_revision: r.pick_data["base_revision"] || r.before_revision,
             baseline: baseline
           ]}

        pick_undone?(parent, r) ->
          {:ok, [expected_objects: current, baseline: undone_baseline(r, before, baseline)]}

        pick_undone?(current, before, after_pick) ->
          {:ok, [expected_objects: current, baseline: undone_baseline(r, before, baseline)]}

        true ->
          changed =
            Enum.find(
              Enum.sort(Enum.uniq(Map.keys(current) ++ Map.keys(before) ++ Map.keys(after_pick))),
              &(current[&1] != after_pick[&1] and current[&1] != before[&1])
            )

          {:error, Clay.Workpad.Drafts.Copy.repick_error(changed || "your design")}
      end
    end
  end

  @doc "Whether the recorded pick was undone, including edits made after the restore."
  def pick_undone?(%Project{} = project, %Round{before_revision: n, picked_at: %DateTime{} = at})
      when is_integer(n) do
    History.restored_to?(project, n, at) or
      case History.get(project, n) do
        %{"hash" => hash} -> hash == History.fingerprint(project)
        _ -> false
      end
  end

  def pick_undone?(_project, _round), do: false

  defp pick_undone?(current, before, after_pick) do
    Enum.all?(Map.keys(before) ++ Map.keys(after_pick), fn id ->
      before[id] == after_pick[id] or current[id] == before[id]
    end)
  end

  defp undone_baseline(r, before, baseline) do
    base = r.pick_data["base_objects"] || before

    Enum.reduce(Map.keys(base) ++ Map.keys(before), baseline, fn id, result ->
      if before[id] == base[id], do: result, else: Map.put(result, id, before[id])
    end)
  end

  defp record_pick_refusal(project, id, reason) do
    if r = round(project, id) do
      if r.pick_state != "picking" do
        Repo.update!(Ecto.Changeset.change(r, pick_state: "failed", pick_error: reason))
        changed(project.id, r.id)
      end
    end
  end

  defp perform_pick(project, round_id) do
    :global.trans({{__MODULE__, project.id}, self()}, fn ->
      r = round(project, round_id)
      p = Enum.find(r.proposals, &(&1.id == r.pick_data["proposal_id"]))
      parent = Projects.get!(project.id)

      try do
        result =
          with true <-
                 (quiet?(parent.id) and quiet?(p.project_id)) ||
                   {:error,
                    "A turn started while this proposal was being picked. Try again when it finishes"} do
            Clay.Workpad.Drafts.Copy.copy_project(
              p.project,
              parent,
              r.pick_data["merge_baseline"] || r.baseline["objects"] || %{},
              expected_objects: r.pick_data["expected_objects"],
              restore_revision: r.pick_data["restore_revision"],
              persist: fn data ->
                fresh = Repo.get!(Round, r.id)

                Repo.update!(
                  Ecto.Changeset.change(fresh, pick_data: Map.merge(fresh.pick_data, data))
                )

                :ok
              end,
              commit: fn revision -> commit_pick(parent, r.id, p, revision) end
            )
          end

        case result do
          {:ok, _} ->
            Enum.each(r.proposals, fn contender ->
              if contender.id != p.id, do: stop_proposal(parent, contender.id)
            end)

            render_pick(parent)
            {:ok, round(parent, r.id)}

          {:error, reason} ->
            fail_pick(r, reason)
        end
      rescue
        error ->
          Logger.warning(Exception.format(:error, error, __STACKTRACE__))
          fail_pick(r, "Clay couldn't finish this pick. Try picking again.")
      catch
        :exit, reason ->
          Logger.warning("Proposal pick exited: #{inspect(reason)}")
          fail_pick(r, "The pick stopped before it finished. Try picking again.")
      after
        wake_round(parent, r)
      end
    end)
  end

  defp commit_pick(parent, id, proposal, revision) do
    r = Repo.get!(Round, id)
    if r.pick_data["switch_agent"], do: adopt(parent, proposal)
    {:ok, after_objects} = Clay.Workpad.Drafts.Copy.project_hashes(parent)

    pick_data =
      r.pick_data
      |> Map.delete("previous")
      |> Map.put("base_revision", r.pick_data["base_revision"] || revision)
      |> Map.put("before_objects", r.pick_data["expected_objects"])
      |> Map.put("after_objects", after_objects)

    Repo.update!(
      Ecto.Changeset.change(r,
        picked_proposal_id: if(proposal, do: proposal.id),
        picked_at: DateTime.utc_now(),
        pick_state: "picked",
        pick_error: nil,
        before_revision: revision,
        pick_data: pick_data
      )
    )

    changed(parent.id, r.id)
    :ok
  end

  defp fail_pick(r, reason) do
    fresh = Repo.get!(Round, r.id)

    cond do
      fresh.pick_state == "picked" ->
        {:ok, round(Projects.get!(r.project_id), r.id)}

      fresh.pick_state == "picking" ->
        Clay.Proposals.PickJournal.rollback(Projects.get!(r.project_id), fresh.pick_data)

        failure =
          case fresh.pick_data["previous"] do
            nil ->
              [pick_state: "failed", pick_error: reason]

            previous ->
              at =
                if previous["picked_at"],
                  do: previous["picked_at"] |> DateTime.from_iso8601() |> elem(1)

              [
                pick_state: "failed",
                pick_error: reason,
                pick_data: previous["pick_data"],
                picked_at: at,
                picked_proposal_id: previous["picked_proposal_id"],
                before_revision: previous["before_revision"]
              ]
          end

        Repo.update!(Ecto.Changeset.change(fresh, failure))
        Clay.Proposals.PickJournal.clean(Projects.get!(r.project_id), fresh.pick_data)
        changed(r.project_id, r.id)
        {:error, reason}

      true ->
        {:error, reason}
    end
  end

  defp render_pick(project) do
    Clay.Jobs.start(project.id, "proposal_pick", fn _ ->
      case Clay.Assembly.render(Projects.get!(project.id)) do
        {:ok, _} -> {:ok, "Picked proposal rendered"}
        {:error, _} -> {:error, "The picked proposal needs a render check"}
      end
    end)
  end

  @doc false
  def picking?(%Project{parent_id: nil, id: id}) when not is_nil(id),
    do:
      enabled?() and
        Repo.exists?(from r in Round, where: r.project_id == ^id and r.pick_state == "picking")

  def picking?(%Project{id: id, parent_id: parent}) when not is_nil(parent) and not is_nil(id),
    do:
      enabled?() and
        Repo.exists?(
          from p in Proposal,
            join: r in Round,
            on: r.id == p.round_id,
            where: p.project_id == ^id and r.pick_state == "picking"
        )

  def picking?(_project), do: false

  defp wake_parent(project) do
    for {pid, _} <- Registry.lookup(Clay.AgentRegistry, project.id),
        do: GenServer.cast(pid, :proposal_ready)
  end

  # A pick holds back new messages to Main and to every contender while it runs
  # (`Queue.admit/1`). Once it ends, each held message starts its turn.
  defp wake_round(project, round) do
    wake_parent(project)

    for contender <- round.proposals,
        not is_nil(contender.project_id),
        do: wake_parent(%{project | id: contender.project_id})
  end

  @doc false
  def recover_picks do
    if enabled?() do
      for r <- Repo.all(from r in Round, where: r.pick_state == "picking"), do: recover_pick(r.id)

      for r <- Repo.all(from r in Round, where: r.pick_state in ["picked", "failed"]),
          {:ok, parent} <- [Projects.get(r.project_id)],
          do: Clay.Proposals.PickJournal.clean(parent, r.pick_data)
    end

    :ok
  end

  @doc false
  def recover_pick(id) do
    with %Round{pick_state: "picking"} = r <- Repo.get(Round, id),
         {:ok, parent} <- Projects.get(r.project_id) do
      :global.trans({{__MODULE__, parent.id}, self()}, fn ->
        History.hold(
          parent,
          "user",
          fn save ->
            Clay.Assembly.while_idle(parent, fn ->
              :global.trans({{Clay.Scene, parent.dir}, self()}, fn ->
                r = Repo.get!(Round, id)

                if r.pick_state == "picking" do
                  if Clay.Proposals.PickJournal.complete?(parent, r.pick_data) do
                    save.("Picked a proposal")

                    p =
                      if r.pick_data["proposal_id"],
                        do: Repo.get!(Proposal, r.pick_data["proposal_id"])

                    commit_pick(parent, r.id, p, r.pick_data["before_revision"])

                    if p do
                      Clay.Workpad.Drafts.Copy.stage_project_renders(
                        Projects.get!(p.project_id),
                        parent
                      )
                    end

                    Drafts.save_main(parent)
                  else
                    Clay.Proposals.PickJournal.rollback(parent, r.pick_data)

                    fail_pick(
                      r,
                      "Clay restarted during the pick. Your design is as it was before."
                    )
                  end

                  Clay.Proposals.PickJournal.clean(parent, r.pick_data)
                end
              end)
            end)
          end,
          allow_empty: true
        )

        wake_parent(parent)
        if Repo.get!(Round, r.id).pick_state == "picked", do: render_pick(parent)
      end)
    end

    :ok
  end

  defp adopt(parent, p) do
    parent = Projects.get!(parent.id)
    fork = Projects.get!(p.project_id)
    session = fork.agent_sessions[p.backend]
    carry? = is_nil(parent.agent_sessions[p.backend])

    resumable? =
      carry? and is_binary(session) and resume_session(p.backend, fork, parent, session) == :ok

    sessions =
      if resumable?,
        do: Map.put_new(parent.agent_sessions, p.backend, session),
        else: parent.agent_sessions

    parent =
      Projects.update(parent,
        agent_backend: p.backend,
        agent_sessions: sessions,
        agent_usage:
          parent.agent_usage ++
            if(resumable?,
              do:
                Enum.filter(
                  fork.agent_usage,
                  &(&1["backend"] == p.backend and &1["session"] == session)
                ),
              else: []
            ),
        moved_from: if(resumable?, do: fork.dir, else: parent.moved_from),
        agent_pick_note:
          if(carry? and not resumable?,
            do:
              "The person picked a proposal. Continue from the design in Main. #{p.metrics["summary"] || ""}",
            else: nil
          )
      )

    set_choice(parent, p)

    if resumable? do
      Projects.update(fork, agent_sessions: Map.delete(fork.agent_sessions, p.backend))

      Chat.append(fork, :note,
        text:
          "This conversation continues in the original project. A follow-up here starts a new one with this proposal's files."
      )
    end

    if carry? and not resumable? do
      Chat.append(parent, :note,
        text: "The next message starts a new conversation with the chosen design.",
        note:
          "The person picked this proposal from a comparison. Continue from the design in Main. #{p.metrics["summary"] || ""}"
      )
    end
  end

  defp resume_session("claude", fork, parent, session),
    do: Clay.Agent.Claude.copy_session(fork.dir, parent.dir, session)

  defp resume_session("codex", _fork, _parent, _session), do: :ok
  defp resume_session(_backend, _fork, _parent, _session), do: {:error, :unsupported}

  defp set_choice(project, choice) do
    if Map.has_key?(project, :agent_settings),
      do:
        Projects.update(project,
          agent_settings: choice_settings(Map.get(project, :agent_settings), choice)
        ),
      else: project
  end

  defp choice_settings(settings, choice) do
    selected =
      %{"model" => choice.model, "effort" => choice.effort}
      |> Map.reject(fn {_, value} -> is_nil(value) end)

    Map.put(settings, choice.backend, selected)
  end

  @spec league(Scope.t(), %{optional(String.t()) => boolean()}) :: [map()]
  def league(%Scope{} = scope, undone_cache \\ %{}) do
    Repo.all(
      from p in Proposal,
        join: r in Round,
        on: r.id == p.round_id,
        join: project in Record,
        on: project.id == r.project_id,
        where: project.tenant_id == ^scope.tenant_id,
        select: {p, r}
    )
    |> Enum.group_by(fn {_proposal, round} -> round.id end)
    |> Enum.flat_map(fn {_id, [{_, round} | _] = rows} ->
      winner =
        case Map.fetch(undone_cache, round.id) do
          {:ok, true} ->
            nil

          {:ok, false} ->
            round.picked_proposal_id

          :error ->
            with %DateTime{} <- round.picked_at,
                 {:ok, project} <- Projects.get(scope, round.project_id),
                 true <- pick_undone?(project, round) do
              nil
            else
              _ -> round.picked_proposal_id
            end
        end

      Enum.map(rows, fn {proposal, _round} -> {proposal, winner} end)
    end)
    |> Enum.group_by(fn {p, _} -> {p.backend, p.model, p.effort} end)
    |> Enum.map(fn {{backend, model, effort}, rows} ->
      %{
        backend: backend,
        model: model,
        effort: effort,
        entered: rows |> Enum.map(fn {p, _} -> p.round_id end) |> Enum.uniq() |> length(),
        won: Enum.count(rows, fn {p, winner} -> p.id == winner end),
        minutes: median(rows, "minutes"),
        cost_usd: median(rows, "cost_usd"),
        usage:
          Metrics.usage(
            for(
              {p, _} <- rows,
              get_in(p.metrics, ["first_run", "state"]) == "done",
              do: {p.backend, p.metrics["first_run"]}
            ),
            :median
          )
      }
    end)
    |> Enum.sort_by(&{-&1.won, &1.backend, &1.model, &1.effort})
  end

  @doc "Whether a fork still belongs to an open comparison."
  def feed_open?(project) do
    Repo.exists?(
      from p in Proposal,
        join: r in Round,
        on: r.id == p.round_id,
        where:
          p.project_id == ^project.id and r.project_id == ^project.parent_id and
            is_nil(r.cancelled_at) and is_nil(r.picked_at) and is_nil(r.swept_at)
    )
  end

  def progress(%Project{parent_id: nil}, _kind, _data), do: :ok

  def progress(project, kind, data),
    do: Chat.broadcast(project.parent_id, {:round, {:progress, project.id, kind, data}})

  def emit_usage(_project, nil, sent, _now), do: sent

  def emit_usage(project, usage, sent, now) do
    if is_nil(sent) or now - sent >= 5_000 do
      live_usage(project, usage)
      Clay.Workpad.studio_cast(Clay.Workpad.studio_context(project), :usage, [], usage)
      now
    else
      sent
    end
  end

  def live_usage(%Project{parent_id: nil}, _usage), do: :ok

  def live_usage(project, usage) do
    metrics = Metrics.live_usage(usage)

    Repo.transact(fn ->
      p = Repo.one(from p in Proposal, where: p.project_id == ^project.id, lock: "FOR UPDATE")

      if p && p.state == :running && mutable?(p),
        do: Repo.update!(Ecto.Changeset.change(p, metrics: Map.merge(p.metrics, metrics)))

      {:ok, nil}
    end)

    progress(project, :usage, metrics)
  end

  def copied(%Project{parent_id: nil}), do: :ok

  def copied(project) do
    generation = Ecto.UUID.generate()

    result =
      Repo.transact(fn ->
        p = Repo.one(from p in Proposal, where: p.project_id == ^project.id, lock: "FOR UPDATE")

        if p && mutable?(p) do
          metrics =
            p.metrics |> Map.put("copy_generation", generation) |> Map.put("copy_checks", nil)

          Repo.update!(Ecto.Changeset.change(p, metrics: metrics))
          {:ok, p.round_id}
        else
          {:ok, nil}
        end
      end)

    case result do
      {:ok, id} when is_binary(id) ->
        Queue.copied(project, generation)
        changed(project.parent_id, id)

      _ ->
        :ok
    end

    :ok
  end

  def check_copy(project, generation) do
    p = Repo.get_by(Proposal, project_id: project.id)

    if p && p.metrics["copy_generation"] == generation && p.state == :running do
      Clay.Jobs.start(
        project.id,
        "proposal_copy_checks",
        fn _ ->
          with {:ok, hashes} <- Clay.Workpad.Drafts.Copy.project_hashes(project) do
            result = Metrics.cheap(project)
            copy_checked(p.id, generation, hashes, result)
          end

          {:ok, "Copy checks finished"}
        end,
        queue: :proposal_checks,
        priority: @check_priority
      )
    end

    :ok
  end

  def copy_checked(id, generation, hashes, result) do
    committed =
      Repo.transact(fn ->
        p = Repo.one(from p in Proposal, where: p.id == ^id, lock: "FOR UPDATE")

        with %Proposal{state: :running} <- p,
             true <- p.metrics["copy_generation"] == generation,
             {:ok, project} <- Projects.get(p.project_id),
             {:ok, ^hashes} <- Clay.Workpad.Drafts.Copy.project_hashes(project),
             true <- mutable?(p) do
          Repo.update!(
            Ecto.Changeset.change(p,
              metrics: Map.put(p.metrics, "copy_checks", result)
            )
          )

          {:ok, Repo.get!(Round, p.round_id)}
        else
          _ -> {:ok, nil}
        end
      end)

    if match?({:ok, %Round{}}, committed) do
      {:ok, round} = committed
      changed(round.project_id, round.id)
    end

    :ok
  end

  @doc false
  def observed(%Project{id: nil}, _entry), do: :ok
  def observed(%Project{parent_id: nil}, _entry), do: :ok

  def observed(project, entry) do
    progress(project, :chat, entry)

    if entry["kind"] == "tool" or entry["kind"] == "image" or
         (entry["kind"] == "pad_item" and match?([_ | _], entry["pictures"])) do
      Repo.transact(fn ->
        p = Repo.one(from p in Proposal, where: p.project_id == ^project.id, lock: "FOR UPDATE")

        if p && p.state == :running && mutable?(p) do
          metrics =
            if entry["kind"] == "tool",
              do: Map.update(p.metrics, "tool_calls", 1, &((&1 || 0) + 1)),
              else: p.metrics

          metrics =
            if entry["kind"] != "tool" and is_nil(metrics["first_picture_seconds"]) do
              {:ok, started, _} = DateTime.from_iso8601(metrics["started_at"])
              {:ok, at, _} = DateTime.from_iso8601(entry["at"])

              Map.put(
                metrics,
                "first_picture_seconds",
                max(DateTime.diff(at, started, :millisecond) / 1000, 0)
              )
            else
              metrics
            end

          Repo.update!(Ecto.Changeset.change(p, metrics: metrics))
          {:ok, p.round_id}
        else
          {:ok, nil}
        end
      end)
    end

    :ok
  end

  @doc """
  Why an answer from a Compare card cannot start a turn in this contender now,
  or nil. It reads the round's one Take-closed rule (`Outcome.closed/2`) under
  the lock a pick claim holds, so a claim in progress refuses it too. The
  contender's agent asks as it admits the answer. After that, a claim on this
  contender, or a per-part Take that copies from it, finds its agent running
  or holding the answer for a turn slot, and refuses. A claim on another
  contender goes ahead, and the answer's turn runs in a fork that pick leaves out.
  """
  @spec answer_closed(Project.t(), boolean) :: String.t() | nil
  def answer_closed(%Project{parent_id: nil}, _repick), do: "This project is not a proposal"

  def answer_closed(fork, repick) do
    result =
      :global.trans(
        {{__MODULE__, fork.parent_id}, self()},
        fn ->
          with %Proposal{round_id: id} <- Repo.get_by(Proposal, project_id: fork.id),
               %Round{} = round <- Repo.get(Round, id) do
            Outcome.closed(round, repick)
          else
            nil -> "This proposal is not in a comparison"
          end
        end,
        [node()],
        0
      )

    if result == :aborted, do: "A pick is in progress", else: result
  end

  @doc false
  def turn_started(%Project{parent_id: nil}, _started), do: :ok

  def turn_started(project, started) do
    if p = Repo.get_by(Proposal, project_id: project.id) do
      if mutable?(p) do
        metrics =
          Map.new(@metrics, &{&1, nil})
          |> Map.put("started_at", DateTime.to_iso8601(started))
          |> Map.put("first_run", p.metrics["first_run"])
          |> Map.put("main_at_start", main_hashes(project))

        Repo.update!(Ecto.Changeset.change(p, state: :running, failure: nil, metrics: metrics))
      else
        touch(p.id)
      end

      changed(project.parent_id, p.round_id)
    end

    :ok
  end

  defp main_hashes(project) do
    case Clay.Workpad.Drafts.Copy.project_hashes(project) do
      {:ok, hashes} -> hashes
      _ -> nil
    end
  end

  defp touch(id),
    do:
      Repo.update_all(from(p in Proposal, where: p.id == ^id),
        set: [updated_at: DateTime.utc_now()]
      )

  @doc false
  def turn_finished(project, started, stopped? \\ false)
  def turn_finished(%Project{parent_id: nil}, _started, _stopped?), do: :ok

  def turn_finished(project, started, stopped?) do
    if p = Repo.get_by(Proposal, project_id: project.id), do: touch(p.id)

    if started do
      {metrics, failure} = Metrics.turn(Projects.get!(project.id), started)
      remember_first_run(project, metrics, failure, stopped?)

      Task.Supervisor.start_child(Clay.TaskSup, fn ->
        finish(project, metrics, failure, stopped?)
      end)
    end

    Queue.release(project.id)
    :ok
  end

  # A queued follow-up can start before the file summary gets a turn. Keep
  # the original measurement before Agent starts the next request.
  defp remember_first_run(project, metrics, failure, stopped?) do
    result =
      Repo.transact(fn ->
        p = Repo.one(from p in Proposal, where: p.project_id == ^project.id, lock: "FOR UPDATE")

        if p && p.metrics["started_at"] == metrics["started_at"] && is_nil(p.metrics["first_run"]) do
          first =
            metrics
            |> Map.take(@first_run_metrics)
            |> Map.put("state", Atom.to_string(ended_state(p, failure, stopped?)))

          {:ok,
           Repo.update!(Ecto.Changeset.change(p, metrics: Map.put(p.metrics, "first_run", first)))}
        else
          {:ok, nil}
        end
      end)

    if match?({:ok, %Proposal{}}, result) do
      {:ok, p} = result
      changed(project.parent_id, p.round_id)
    end

    :ok
  end

  defp finish(project, metrics, failure, stopped?) do
    proposal = Repo.get_by!(Proposal, project_id: project.id)
    r = Repo.get!(Round, proposal.round_id)

    metrics =
      metrics
      |> Map.merge(Metrics.changes(project, r.baseline["objects"] || %{}))
      |> Map.put("main_at_start", proposal.metrics["main_at_start"])

    result =
      Repo.transact(fn ->
        p = Repo.one(from p in Proposal, where: p.project_id == ^project.id, lock: "FOR UPDATE")

        if p && p.metrics["started_at"] == metrics["started_at"] do
          state = ended_state(p, failure, stopped?)
          failure = failure && kept_work(failure, metrics["changed"])

          metrics =
            Map.put(
              metrics,
              "first_run",
              p.metrics["first_run"] ||
                Map.put(
                  Map.take(metrics, @first_run_metrics),
                  "state",
                  Atom.to_string(state)
                )
            )

          {:ok,
           Repo.update!(
             Ecto.Changeset.change(p, state: state, failure: failure, metrics: metrics)
           )}
        else
          {:ok, nil}
        end
      end)

    if match?({:ok, %Proposal{}}, result) do
      {:ok, p} = result
      changed(project.parent_id, p.round_id)
      land(p.id)
      schedule_round_checks(p.round_id)
    end
  end

  # Checks run their tools beside the agents still at work, so an open round
  # scores its contenders once its last turn ends. A stopped or picked round
  # scores each contender as its turn ends. One finish at a time decides, so
  # two turns ending together schedule each contender once.
  defp schedule_round_checks(round_id) do
    :global.trans(
      {{__MODULE__, :checks, round_id}, self()},
      fn ->
        round = Repo.get!(Round, round_id)
        proposals = Repo.all(from p in Proposal, where: p.round_id == ^round_id)
        {over, working} = Enum.split_with(proposals, &turn_over?/1)

        if working == [] or not Round.open?(round),
          do: Enum.each(over, &schedule_checks/1)
      end,
      [node()]
    )

    :ok
  end

  # Stop can mark an idle contender stopped while its finish still has to
  # record when the turn ended.
  defp turn_over?(p) do
    p.state not in [:queued, :running] and
      (is_nil(p.metrics["started_at"]) or not is_nil(p.metrics["finished_at"]))
  end

  # A turn that failed after copying parts still has them, and they can be picked.
  defp kept_work(failure, [_ | _] = changed) do
    parts =
      if length(changed) == 1,
        do: "1 changed part is",
        else: "#{length(changed)} changed parts are"

    "#{String.trim_trailing(failure, ".")}. Its work is kept: #{parts} in this proposal."
  end

  defp kept_work(failure, _changed), do: failure

  # Take copies a contender's Main, but its stage tile draws its working draft
  # over that Main. A turn that ended with Main where it started left its work
  # only in that draft, so the draft's changed parts go into Main, and Take takes
  # what the stage showed. It runs after the turn's state is saved, once per
  # proposal at a time, and never while a turn runs or after a pick.
  @doc false
  def land(id) do
    :global.trans({{__MODULE__, :land, id}, self()}, fn ->
      with %Proposal{state: state} = p when state in [:done, :stopped, :failed] <-
             Repo.get(Proposal, id),
           false <- p.metrics["has_question"] == true,
           %Round{picked_at: nil, swept_at: nil} = r <- Repo.get(Round, p.round_id),
           {:ok, project} <- Projects.get(p.project_id),
           start = p.metrics["main_at_start"] || r.baseline["objects"] || %{},
           :landed <- land_working_draft(project, start) do
        remeasure(p, project, r)
        :landed
      else
        _ -> :kept
      end
    end)
  end

  # Boot recovery and a dead agent end a turn without its closing measurement.
  # The copy runs apart from them, so a render never holds application readiness.
  defp land_later(id), do: Task.Supervisor.start_child(Clay.TaskSup, fn -> land(id) end)

  # When the owner takes a proposal whose changes are still in a working draft
  # (for instance when it also asked a question), land that draft into contender
  # Main so Take can copy it immediately.
  defp maybe_land_before_pick(r, p) do
    changed? = p.metrics["changed"] == true or match?([_ | _], p.metrics["changed"])

    if Clay.Hosted.owner_mode?() and p.project != nil and p.state in [:done, :stopped, :failed] and
         not changed? do
      start = p.metrics["main_at_start"] || r.baseline["objects"] || %{}
      _ = land_for_pick(p, r, start)
      %{Repo.get!(Proposal, p.id) | project: Projects.get!(p.project_id)}
    else
      p
    end
  end

  defp land_for_pick(p, r, start) do
    :global.trans({{__MODULE__, :land, p.id}, self()}, fn ->
      with nil <- Clay.Agent.turn(p.project_id),
           {:ok, ^start} <- Clay.Workpad.Drafts.Copy.project_hashes(p.project),
           uncopied = Drafts.uncopied(p.project, nil),
           %{"id" => draft_id, "objects" => [_ | _] = ids} <-
             pick_draft_to_land(p.project, uncopied),
           {:ok, _report} <- copy_draft(p.project, draft_id, ids) do
        remeasure(p, p.project, r)
        :landed
      else
        _ -> :kept
      end
    end)
  end

  defp pick_draft_to_land(project, uncopied) do
    case Drafts.working(project) do
      {meta, _manifest} ->
        Enum.find(uncopied, &(&1["id"] == meta["id"])) || List.first(uncopied)

      nil ->
        List.first(uncopied)
    end
  end

  defp land_working_draft(project, start) do
    with nil <- Clay.Agent.turn(project.id),
         {:ok, ^start} <- Clay.Workpad.Drafts.Copy.project_hashes(project),
         {meta, _manifest} <- Drafts.working(project),
         %{"objects" => [_ | _] = ids} <-
           Enum.find(Drafts.uncopied(project, nil), &(&1["id"] == meta["id"])) do
      case copy_draft(project, meta["id"], ids) do
        {:ok, report} ->
          scene = Clay.Scene.load(project)
          parts = Enum.map_join(report.copied, ", ", &Outcome.part_name(&1, [scene]))

          Chat.append(project, :status,
            text:
              "Clay copied draft \"#{meta["name"]}\" into this proposal's Main, so Take can use it: #{parts}.",
            level: "info"
          )

          :landed

        {:error, message} ->
          # A turn that started owns the files. Any other refusal is said, but as
          # info, so a later turn's measurement never reads it as its failure.
          if message != Clay.Workpad.Drafts.Copy.started() do
            Chat.append(project, :status,
              text:
                "Clay couldn't copy draft \"#{meta["name"]}\" into this proposal's Main, so Take can't use it yet. #{message}",
              level: "info"
            )
          end

          :kept
      end
    else
      _ -> :kept
    end
  end

  # The draft renders before it lands, in a contender render slot like an
  # agent's own copy.
  defp copy_draft(project, draft_id, ids) do
    case Queue.render(nil, true) do
      {:ok, token} ->
        try do
          Clay.Workpad.Drafts.Copy.copy(project, draft_id, "main", ids, replace: true, idle: true)
        after
          Queue.render_done(token)
        end

      {:error, :timeout} ->
        {:error, Clay.Workpad.Drafts.Copy.busy()}
    end
  end

  defp remeasure(p, project, r) do
    measured =
      project
      |> Metrics.changes(r.baseline["objects"] || %{})
      |> Map.put("parts", part_count(project))

    result =
      Repo.transact(fn ->
        case Repo.one(from row in Proposal, where: row.id == ^p.id, lock: "FOR UPDATE") do
          %Proposal{state: state} = q when state in [:done, :stopped, :failed] ->
            if q.metrics["started_at"] == p.metrics["started_at"] do
              failure = q.failure && kept_work(q.failure, measured["changed"])
              metrics = Map.merge(q.metrics, measured)
              {:ok, Repo.update!(Ecto.Changeset.change(q, failure: failure, metrics: metrics))}
            else
              {:ok, nil}
            end

          _ ->
            {:ok, nil}
        end
      end)

    with {:ok, %Proposal{} = q} <- result do
      changed(r.project_id, r.id)
      schedule_round_checks(q.round_id)
    end
  end

  defp part_count(project),
    do: Enum.count(Clay.Scene.load(project).objects, &(&1.role == "part"))

  defp ended_state(p, failure, stopped?) do
    cond do
      stopped? or p.state == :stopped -> :stopped
      failure -> :failed
      true -> :done
    end
  end

  @doc false
  def queued(project) do
    if (p = Repo.get_by(Proposal, project_id: project.id)) && mutable?(p) && not picking?(project) do
      metrics = Map.delete(p.metrics, "setup")

      Repo.update!(
        Ecto.Changeset.change(p,
          state: :queued,
          metrics: metrics,
          updated_at: DateTime.utc_now()
        )
      )

      changed(project.parent_id, p.round_id)
    end

    :ok
  end

  defp mutable?(p), do: is_nil(Repo.get!(Round, p.round_id).picked_at)

  @doc false
  def schedule_checks(p) do
    if p.project_id && p.metrics["changed"] not in [false, []] && p.metrics["started_at"] &&
         is_nil(p.metrics["checks"]) && p.state in [:done, :stopped, :failed] &&
         not checks_scheduled?(p) do
      Clay.Jobs.start(
        p.project_id,
        "proposal_checks",
        fn _ ->
          case Projects.get(p.project_id) do
            {:ok, project} -> scored(p.id, p.metrics["started_at"], Metrics.score(project))
            _ -> :ok
          end

          {:ok, "Proposal checks finished"}
        end,
        queue: :proposal_checks,
        priority: @check_priority
      )
    end

    :ok
  end

  # A turn's checks are scheduled once. A job lost to a restart counts as
  # never scheduled, so recovery schedules it again.
  defp checks_scheduled?(p) do
    case DateTime.from_iso8601(p.metrics["started_at"]) do
      {:ok, started, _offset} ->
        Repo.exists?(
          from j in Clay.Jobs.Record,
            where:
              j.project_id == ^p.project_id and j.kind == "proposal_checks" and
                j.status != :error and j.inserted_at >= ^started
        )

      _ ->
        false
    end
  end

  @doc false
  def scored(id, started_at, result) do
    committed =
      Repo.transact(fn ->
        p = Repo.one(from p in Proposal, where: p.id == ^id, lock: "FOR UPDATE")

        if p && p.metrics["started_at"] == started_at do
          Repo.update!(Ecto.Changeset.change(p, metrics: Map.merge(p.metrics, result)))
          {:ok, Repo.get!(Round, p.round_id)}
        else
          {:ok, nil}
        end
      end)

    if match?({:ok, %Round{}}, committed) do
      {:ok, r} = committed
      changed(r.project_id, r.id)
    end

    :ok
  end

  @doc false
  def interrupted(project_id, message) do
    if p = Repo.get_by(Proposal, project_id: project_id) do
      if p.state in [:queued, :running] && mutable?(p) do
        r = Repo.get!(Round, p.round_id)
        metrics = Map.put(p.metrics, "finished_at", DateTime.to_iso8601(DateTime.utc_now()))

        metrics =
          case Projects.get(project_id) do
            {:ok, project} ->
              metrics
              |> Map.merge(Metrics.changes(project, r.baseline["objects"] || %{}))
              |> Map.put("parts", part_count(project))

            _ ->
              metrics
          end

        Repo.update!(Ecto.Changeset.change(p, state: :failed, failure: message, metrics: metrics))
        changed(r.project_id, r.id)
        land_later(p.id)
      end
    end

    :ok
  end

  @doc false
  def recover(booted_at \\ nil) do
    cutoff = booted_at || DateTime.utc_now()

    if enabled?() do
      for p <-
            Repo.all(
              from p in Proposal,
                join: r in Round,
                on: r.id == p.round_id,
                where:
                  p.state in [:queued, :running] and p.updated_at < ^cutoff and
                    (not is_nil(r.cancelled_at) or not is_nil(r.picked_at))
            ) do
        Repo.update!(Ecto.Changeset.change(p, state: :stopped))
        r = Repo.get!(Round, p.round_id)
        changed(r.project_id, r.id)
        land_later(p.id)
      end

      for p <- Repo.all(from p in Proposal, where: p.state == :running and p.updated_at < ^cutoff),
          do:
            interrupted(
              p.project_id,
              "Clay restarted during this turn. Open the proposal to continue"
            )

      for p <-
            Repo.all(
              from p in Proposal,
                where: p.state == :queued and p.updated_at < ^cutoff,
                order_by: [asc: p.inserted_at, asc: p.id]
            ) do
        if is_nil(p.metrics["started_at"]),
          do: recover_queued(p, cutoff),
          else:
            interrupted(
              p.project_id,
              "Clay restarted before your follow-up started. Send it again."
            )
      end

      for p <-
            Repo.all(
              from p in Proposal,
                join: r in Round,
                on: r.id == p.round_id,
                where: is_nil(r.swept_at) and p.state in [:done, :stopped, :failed]
            ),
          do: schedule_checks(p)
    end

    :ok
  end

  @doc false
  def start_failure(:history_not_saved),
    do: "Clay couldn't save this proposal's starting point. Try Compare again."

  def start_failure(:submission_interrupted),
    do: "Clay couldn't confirm that this proposal started. Open it before trying again."

  def start_failure(_reason),
    do: "The agent couldn't start. Check that it is signed in, then try again."

  defp startup_wait,
    do: Application.get_env(:clay, :proposal_startup_wait_ms, to_timeout(minute: 2))

  defp startup_queue_wait,
    do: Application.get_env(:clay, :proposal_startup_queue_wait_ms, to_timeout(minute: 10))

  # The agent's first draft call needs the render lock this job holds. The job
  # tells the agent when it starts and when it ends. Skipping `views.png` avoids
  # a Python render per contender on startup; forks inherit Main's thumbnail.
  defp startup_render(p, starter) do
    Clay.Jobs.start(
      p.project_id,
      "proposal_render",
      fn _ ->
        send(starter, :startup_render_started)

        try do
          case Clay.Assembly.render(p.project, views: false) do
            {:ok, _} -> {:ok, "Proposal ready"}
            {:error, _} -> {:error, "The proposal needs a render check"}
          end
        after
          send(starter, :startup_rendered)
        end
      end,
      queue: :proposal_checks
    )
  rescue
    error ->
      send(starter, :startup_rendered)
      reraise error, __STACKTRACE__
  end

  # A new fork's agent waits for its startup render to finish, or for `wait`
  # from when the render starts. Time the render waits for a queue slot does not
  # count toward `wait` but has its own limit, so a render job that ends without
  # running, or never gets a slot, cannot hold the agent for good.
  defp await_startup_render(wait) do
    receive do
      :startup_render_started ->
        receive do
          :startup_rendered -> :ok
        after
          wait -> :ok
        end

      :startup_rendered ->
        :ok
    after
      startup_queue_wait() -> :ok
    end
  end

  # Hands a pre-boot never-started queued proposal to its agent inside startup
  # recovery's retry boundary. Does not wait for the agent's turn to finish,
  # leaves updated_at untouched until the agent accepts the request, and lets
  # database connection failures propagate to Clay.RuntimeRecovery for retry.
  defp recover_queued(p, cutoff) do
    :global.trans({{__MODULE__, p.project_id}, self()}, fn ->
      with %Proposal{state: :queued} = fresh <- Repo.get(Proposal, p.id),
           true <-
             is_nil(fresh.metrics["started_at"]) and DateTime.before?(fresh.updated_at, cutoff),
           %Round{cancelled_at: nil, picked_at: nil} = r <- Repo.get(Round, fresh.round_id),
           {:ok, fork} <- Projects.get(fresh.project_id) do
        recover_handoff(fresh, r, fork)
      end
    end)
  end

  defp recover_handoff(p, r, fork) do
    deliver =
      Application.get_env(:clay, :proposal_recovery_deliver, &Clay.Agent.deliver_proposal/3)

    try do
      case deliver.(fork.id, r.request, r.images) do
        :ok ->
          :ok

        {:error, reason} ->
          Logger.warning("Proposal could not start: #{inspect(reason)}")
          interrupted(fork.id, start_failure(reason))
      end
    rescue
      error in [DBConnection.ConnectionError, Postgrex.Error] ->
        reraise error, __STACKTRACE__

      error ->
        Logger.warning(Exception.format(:error, error, __STACKTRACE__))
        interrupted(p.project_id, start_failure(:unknown))
    catch
      :exit, _ ->
        interrupted(p.project_id, "The agent stopped before its turn could start")
    end
  end

  # Starts the agent in a task and returns it. A positive `wait` holds a new
  # fork's agent for its startup render.
  defp dispatch(p, wait) do
    Task.Supervisor.start_child(Clay.TaskSup, fn ->
      if wait > 0, do: await_startup_render(wait)

      :global.trans({{__MODULE__, p.project_id}, self()}, fn ->
        try do
          with %Proposal{state: :queued} = p <- Repo.get(Proposal, p.id),
               %Round{cancelled_at: nil, picked_at: nil} = r <- Repo.get(Round, p.round_id),
               {:ok, fork} <- Projects.get(p.project_id) do
            set_setup_step(p, fork.parent_id, "starting")

            case Clay.Agent.send_message(fork.id, r.request, r.images) do
              :ok ->
                :ok

              {:error, reason} ->
                Logger.warning("Proposal could not start: #{inspect(reason)}")
                interrupted(fork.id, start_failure(reason))
            end
          end
        rescue
          error ->
            Logger.warning(Exception.format(:error, error, __STACKTRACE__))
            interrupted(p.project_id, start_failure(:unknown))
        catch
          :exit, _ -> interrupted(p.project_id, "The agent stopped before its turn could start")
        end
      end)
    end)
  end

  @doc "Removes inactive proposal folders after seven days. Verdicts and measurements remain."
  def sweep(opts \\ []) do
    cutoff = DateTime.add(Keyword.get(opts, :now, DateTime.utc_now()), -7, :day)

    if enabled?() do
      for r <- Repo.all(from r in Round, where: r.updated_at < ^cutoff and is_nil(r.swept_at)) do
        sweep_round(r, cutoff)
      end
    end

    :ok
  end

  defp sweep_round(r, cutoff) do
    contenders =
      Repo.all(from p in Proposal, where: p.round_id == ^r.id)
      |> Enum.reject(&(&1.id == r.picked_proposal_id))

    ids = contenders |> Enum.map(& &1.project_id) |> Enum.reject(&is_nil/1)

    inactive? =
      Enum.all?(contenders, fn p ->
        p.state not in [:running, :queued] and DateTime.compare(p.updated_at, cutoff) == :lt
      end)

    if inactive? and Queue.retire(ids) == :ok do
      try do
        results = Enum.map(contenders, &sweep_fork(r, &1))

        if Enum.all?(results, &(&1 == :ok)) do
          Repo.update!(Ecto.Changeset.change(r, swept_at: DateTime.utc_now()))
          changed(r.project_id, r.id)
        end
      after
        Queue.finish_retiring(ids)
      end
    end
  end

  defp backend_label(backend),
    do:
      Map.get(
        %{
          "claude" => "Claude",
          "codex" => "Codex",
          "antigravity" => "Antigravity",
          "grok" => "Grok"
        },
        backend,
        "The agent"
      )

  # A claim needs the agent free: no turn, and no message waiting for one, since
  # a message held for a turn slot would run on a fork already in Main.
  defp idle?(id), do: agent_status(id) == :idle

  # Inside a claimed pick, the round holds back new messages until it ends
  # (`Queue.admit/1`), so one waiting is no turn.
  defp quiet?(id), do: agent_status(id) in [:idle, :queued]

  defp agent_status(id) do
    Clay.Agent.status(id, to_timeout(minute: 1))
  catch
    :exit, _ -> :unknown
  end

  defp sweep_fork(_round, %Proposal{project_id: nil}), do: :ok

  defp sweep_fork(round, p) do
    with {:ok, parent} <- Projects.get(round.project_id),
         %Record{} = record <- Repo.get(Record, p.project_id),
         {:ok, base} <- Projects.safe_path(parent, ".clay/proposals"),
         {:ok, directory} <- Projects.safe_path(parent, record.dir),
         true <- String.starts_with?(directory, base <> "/") do
      case Registry.lookup(Clay.AgentRegistry, record.id) do
        [{pid, _}] -> DynamicSupervisor.terminate_child(Clay.AgentSup, pid)
        [] -> :ok
      end

      fork = %Project{
        id: record.id,
        tenant_id: record.tenant_id,
        parent_id: parent.id,
        slug: record.slug,
        dir: record.dir
      }

      Clay.Assembly.while_idle(fork, fn ->
        Chat.clear(fork)

        with :ok <- Clay.SafePath.rm_rf(directory) do
          Repo.delete!(record)
          :ok
        else
          _ -> :error
        end
      end)
    else
      _ -> :error
    end
  end

  defp median(rows, field) do
    values =
      for {p, _} <- rows,
          get_in(p.metrics, ["first_run", "state"]) == "done",
          value = p.metrics["first_run"][field],
          is_number(value),
          do: value

    values = Enum.sort(values)

    case length(values) do
      0 -> nil
      n when rem(n, 2) == 1 -> Enum.at(values, div(n, 2))
      n -> (Enum.at(values, div(n, 2) - 1) + Enum.at(values, div(n, 2))) / 2
    end
  end

  defp load(round) do
    round =
      Repo.preload(round,
        proposals: from(p in Proposal, order_by: [asc: p.inserted_at, asc: p.id])
      )

    %{
      round
      | proposals:
          Enum.map(round.proposals, fn p ->
            project =
              case Projects.get(p.project_id) do
                {:ok, project} -> project
                _ -> nil
              end

            %{p | project: project}
          end)
    }
  end

  defp set_setup_step(p, parent_id, step) do
    if p.metrics["setup"] != step do
      Repo.update!(Ecto.Changeset.change(p, metrics: Map.put(p.metrics, "setup", step)))
      changed(parent_id, p.round_id)
    end
  end

  defp prepare_fork(parent, root, round_id, n, choice, images, plan) do
    dir = Path.join(root, <<?a + n>>)
    {:ok, dir} = Projects.safe_path(parent, dir)
    File.mkdir_p!(Project.clay_dir(%{parent | dir: dir}))
    Files.clone(parent, dir, images, plan)
    slug = parent.slug <> "__proposal_" <> String.slice(round_id, 0, 12) <> "_" <> <<?a + n>>

    fork = %{
      parent
      | id: Ecto.UUID.generate(),
        parent_id: parent.id,
        dir: dir,
        slug: slug,
        agent_backend: choice.backend,
        agent_sessions: %{},
        auto_title: false,
        move_folder: false,
        moved_from: nil,
        agent_pick_note: nil,
        agent_usage: [],
        allowance_pause: nil
    }

    fork =
      if Map.has_key?(fork, :agent_settings),
        do: Map.put(fork, :agent_settings, choice_settings(%{}, choice)),
        else: fork

    Projects.update(fork, title: parent.title)
  end

  defp validate_start(project, request, lineup, images) do
    cond do
      not enabled?() ->
        {:error, "Compare needs Clay running on a Mac"}

      is_nil(project.id) or not is_nil(project.parent_id) ->
        {:error, "Start a comparison from the original project"}

      not is_binary(request) or String.trim(request) == "" or String.contains?(request, <<0>>) ->
        {:error, "Describe what you want the agents to make"}

      not is_list(lineup) or length(lineup) not in 2..4 ->
        {:error, "Choose between 2 and 4 agents"}

      not Enum.all?(lineup, &valid_choice?/1) ->
        {:error, "Choose an available agent, model and effort"}

      not is_list(images) or not Enum.all?(images, &is_binary/1) ->
        {:error, "Images must be project file paths"}

      true ->
        :ok
    end
  end

  # Pick and start share this test: a turn on the parent would move Main under the baseline.
  # A message waits only while a pick holds it back, and it runs once the pick lands.
  defp parent_idle(project) do
    case agent_status(project.id) do
      :idle -> :ok
      :queued -> {:error, "A pick is landing on this project. Start Compare when it finishes."}
      _ -> {:error, turn_running_message(project)}
    end
  end

  @doc "Why Compare cannot start while the project's own agent turn runs."
  def turn_running_message(project) do
    "#{backend_label(project.agent_backend)} is still working on this project. " <>
      "Start Compare when the turn finishes, or stop the turn."
  end

  @doc """
  What a parent's agent must hear after copying `parts` to Main while a comparison is open, or
  nil. The copy stands. The round's baseline is the earlier Main, so the same parts collide at Take.
  """
  @spec main_copy_note(Project.t(), [String.t()]) :: String.t() | nil
  def main_copy_note(project, parts) do
    if open_round?(project) do
      changed = if parts == [], do: "these parts", else: Enum.join(parts, ", ")

      "A comparison is open on this project. Its agents started from Main as it was before " <>
        "this copy, so Take refuses a proposal that also changed #{changed}, " <>
        Outcome.by_part_for_agent() <> ". Tell the person that Main moved under the comparison."
    end
  end

  defp valid_choice?(%{backend: backend, model: model, effort: effort}) do
    offered? = backend in Backend.names()
    models = if offered?, do: catalog(:models, [backend], []), else: []

    cond do
      not offered? ->
        false

      is_nil(model) and is_nil(effort) ->
        true

      is_nil(model) and is_binary(effort) ->
        effort in catalog(:default_efforts, [nil, backend], [])

      is_nil(model) ->
        false

      not is_binary(model) or not (is_binary(effort) or is_nil(effort)) ->
        false

      models == [] ->
        false

      true ->
        Enum.any?(models, &(&1.id == model and (is_nil(effort) or effort in &1.efforts)))
    end
  end

  defp valid_choice?(_), do: false

  defp catalog(fun, args, fallback) do
    module = Clay.Agent.Catalog

    if Code.ensure_loaded?(module) and function_exported?(module, fun, length(args)),
      do: apply(module, fun, args),
      else: fallback
  end

  def lifecycle_topic(round_id), do: "proposal_round:#{round_id}"

  defp changed(parent_id, round_id) do
    Chat.broadcast(parent_id, {:round, round_id})

    Phoenix.PubSub.broadcast(
      Clay.PubSub,
      lifecycle_topic(round_id),
      {:proposal_round, parent_id, round_id}
    )
  end
end
