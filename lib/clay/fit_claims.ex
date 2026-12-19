defmodule Clay.FitClaims do
  @moduledoc """
  Fit or it's free. When a printed part
  doesn't fit, the user photographs it on the Clay mat and `open/4` records a
  claim on that part: one per part, refused once there's no fit credit left to
  give back. The same photo file can't open a second claim, though a re-encoded
  copy can: the monthly cap and the fit grants are what bound payouts. The
  revision that fixes it settles the claim and gets back what it cost, from the
  tenant's fit credit (`fit` and `pack_fit` grants) into the grants it drew on,
  as long as it changed the claimed part and nothing else.

  Locally, `Clay.Agent` settles on its own: `snapshot/1` fingerprints every
  object when a turn starts on a project with an open claim, and
  `settle_turn/4` compares them when the turn's revision is saved. Hosted turns
  run on a worker; `Clay.FitClaims.Hosted` opens and settles their claims from
  worker events, with `open_checked/3` and `settle_changed/6`. An object's
  fingerprint covers its scene entry and the project files its source reads
  (`include`, `use`, `import` and `surface`, relative to the file, each read
  once); a project whose objects read too many files settles nothing. A hosted
  turn's cost is its session's ledger reservations; a local turn runs outside
  the ledger (the user's own agent CLI), so it settles the claim for nothing.

  The monthly cap per usage plan and the alert threshold live in config
  (`:clay, :fit_claims`). A nil cap means none beyond the fit grants (a credit
  pack's are 10% of the credits bought); a plan that isn't listed can't claim.
  A claim beyond the threshold in seven days emits
  `[:clay, :fit_claims, :limit_breach]`, which the reporter sends as the
  `FitCreditClaimLimitBreaches` security metric.
  """

  import Ecto.Query
  require Logger

  alias Clay.{Authz, Project, Repo, Scene, Tracing}
  alias Clay.Accounts.{Scope, Tenant}
  alias Clay.Billing.Catalog
  alias Clay.FitClaims.Claim
  alias Clay.Scene.Object
  alias Clay.Usage.{Account, Grant}

  # `include <path>` and `use <path>` wherever OpenSCAD's lexer takes them,
  # after code or a comment on the same line too. The path runs to the next
  # `>`, tab or line break; one left unclosed still ends the match, so a line
  # of `use <` is scanned once, not again from each `<` in it.
  @includes ~r/\b(?:include|use)[ \t\r\n>]*<([^\t\r\n>]*)(>?)/
  @imports ~r/\b(?:import|surface)\s*\(\s*(?:file\s*=\s*)?"([^"]+)"/

  # Every object's source files together, a file counted once for each
  # object that reads it, beyond which fingerprints/2 gives up.
  @max_source_reads 100_000
  @name_length 80
  @names_listed 3

  @used_photo "That photo already opened a fit claim. Take a new one with this part on the mat."

  @doc """
  Opens a claim on `part_id` of `project`. `photo` is a project-relative image
  of the part on the Clay mat that hasn't opened a claim before. Returns
  `{:ok, claim}` or `{:error, message}` saying what to do instead.
  """
  @spec open(Scope.t(), Project.t(), String.t(), String.t()) ::
          {:ok, Claim.t()} | {:error, String.t()}
  def open(%Scope{} = scope, %Project{} = project, part_id, photo) do
    with :ok <- authorize(scope, project),
         :ok <- printed_part(Scene.load(project).objects, part_id),
         {:ok, mat} <- Tracing.check_mat(project, photo),
         {:ok, sha256} <- sha256(project, photo),
         {:ok, claim} <-
           insert(project, %{
             part_id: part_id,
             photo: photo,
             photo_sha256: sha256,
             paper: mat["paper"]
           }) do
      alert_on_burst(claim)
      {:ok, claim}
    end
  end

  @doc """
  Opens a claim from a photo checked elsewhere: a hosted worker found the mat
  on it and the control plane verified the staged object (`Clay.FitClaims.Hosted`).
  `objects` is the project's scene. `fields` are the claim's: `part_id`,
  `photo` (the staged key), `photo_sha256` (its verified digest) and `paper`,
  and optionally `inserted_at` and `tree`. It may run inside the caller's
  transaction, so the caller passes the claim to `alert_on_burst/1` once that
  commits.
  """
  @spec open_checked(Project.t(), [Object.t()], map()) :: {:ok, Claim.t()} | {:error, String.t()}
  def open_checked(%Project{} = project, objects, %{part_id: part_id} = fields) do
    with :ok <- printed_part(objects, part_id), do: insert(project, fields)
  end

  @doc """
  Whether a photo with digest `sha256` could open a claim on `part_id` now:
  `:ok`, or the refusal `open_checked/3` would give, without the scene.
  `open_checked/3` checks again under the tenant's lock.
  """
  @spec check_open(Project.t(), String.t(), String.t()) :: :ok | {:error, String.t()}
  def check_open(%Project{} = project, part_id, sha256) do
    with :ok <- unclaimed(project, part_id),
         :ok <- new_photo(project.tenant_id, sha256),
         do: headroom(project.tenant_id)
  end

  @doc """
  Emits the limit-breach alert when the tenant of `claim`, just opened, has
  opened more than `weekly_alert_after` claims in seven days.
  """
  @spec alert_on_burst(Claim.t()) :: :ok
  def alert_on_burst(%Claim{tenant_id: tenant_id}) do
    week_ago = DateTime.add(DateTime.utc_now(), -7, :day)

    recent =
      Repo.aggregate(
        from(c in Claim, where: c.tenant_id == ^tenant_id and c.inserted_at > ^week_ago),
        :count
      )

    if recent > config()["weekly_alert_after"] do
      Logger.warning(%{event: :fit_claim_limit_breach, tenant_id: tenant_id, claims_7d: recent})
      :telemetry.execute([:clay, :fit_claims, :limit_breach], %{count: 1}, %{})
    end

    :ok
  end

  # Refusals come back as {:ok, {:refused, message}}, so they commit instead
  # of rolling back a caller's transaction (Clay.FitClaims.Hosted); nothing
  # was written by then.
  defp insert(project, %{part_id: part_id, photo_sha256: sha256} = fields) do
    Repo.transact(fn ->
      lock_tenant(project.tenant_id)

      case check_open(project, part_id, sha256) do
        :ok ->
          %Claim{tenant_id: project.tenant_id, project_id: project.id}
          |> Ecto.Changeset.change(fields)
          |> Ecto.Changeset.unique_constraint(:part_id,
            name: :fit_claims_project_id_part_id_index
          )
          |> Ecto.Changeset.unique_constraint(:photo_sha256,
            name: :fit_claims_tenant_id_photo_sha256_index
          )
          |> Repo.insert()

        {:error, message} ->
          {:ok, {:refused, message}}
      end
    end)
    |> case do
      {:ok, {:refused, message}} -> {:error, message}
      {:ok, claim} -> {:ok, claim}
      {:error, %{errors: [{:photo_sha256, _} | _]}} -> {:error, @used_photo}
      {:error, _} -> {:error, already_claimed(part_id)}
    end
  end

  @doc """
  Fingerprints of the project's scene objects when it has an open claim, for
  `settle_turn/4`; nil otherwise, on a worker, which has no database, and when
  the sources are too many to fingerprint (`fingerprints/2`).
  """
  @spec snapshot(Project.t()) :: %{String.t() => binary()} | nil
  def snapshot(%Project{} = project) do
    with :control <- Clay.Hosted.role(),
         true <-
           Repo.exists?(
             from c in Claim, where: c.project_id == ^project.id and is_nil(c.settled_at)
           ),
         {:ok, prints} <- fingerprints(project) do
      prints
    else
      _ -> nil
    end
  end

  @doc """
  Settles the project's open claim on the part a local agent turn changed, if
  any. `before` is `snapshot/1` from the turn's start, `started_at` when it
  started and `revision` the number of the revision it saved. The turn ran
  outside the ledger, so the claim settles for nothing. Returns `:none` when
  the turn left every claimed part alone, `{:ok, claim}`, or
  `{:error, claim, message}` when the claim stays open because the turn
  changed other objects too.
  """
  @spec settle_turn(Project.t(), map() | nil, DateTime.t(), pos_integer() | nil) ::
          :none | {:ok, Claim.t()} | {:error, Claim.t(), String.t()}
  def settle_turn(_project, nil, _started_at, _revision), do: :none

  def settle_turn(%Project{} = project, before, started_at, revision) do
    case fingerprints(project) do
      {:ok, now} ->
        settle_changed(
          project,
          Scene.load(project).objects,
          changed(before, now),
          [],
          revision,
          started_at
        )

      {:error, _} ->
        :none
    end
  end

  @doc """
  Settles the project's oldest open claim on one of the `changed` object ids,
  with the turn's settled `reservations` as its cost, and returns as
  `settle_turn/4` does. A settled claim carries the credits it gave back: up
  to the turn's cost, within the month's cap and the fit credit left. It stays
  open when the turn's requests already settled another claim too, and the
  turn settles nothing (`:none`) when another turn settled the claim first.
  `objects` is the scene after the turn, for part names. Only a claim opened
  by `started_at`, when the turn started, can settle: a turn already running
  when the claim opened wasn't asked to fix it. Nor can one compared for a
  turn command written at or after `started_at` (`checked_turn_at`, hosted),
  so a claim is compared at most once per turn command.
  """
  @spec settle_changed(
          Project.t(),
          [Object.t()],
          [String.t()],
          [Ecto.UUID.t()],
          integer() | nil,
          DateTime.t()
        ) :: :none | {:ok, Claim.t()} | {:error, Claim.t(), String.t()}
  def settle_changed(%Project{} = project, objects, changed, reservations, revision, started_at) do
    claim =
      Repo.one(
        from c in settleable(project.id, started_at),
          where: c.part_id in ^changed,
          order_by: c.inserted_at,
          limit: 1
      )

    with %Claim{} <- claim,
         {:ok, settled} <- settle(objects, claim, changed, reservations, revision, started_at) do
      {:ok, settled}
    else
      nil -> :none
      :gone -> :none
      {:error, message} -> {:error, claim, message}
    end
  end

  @doc """
  The project's claims a turn whose command was written at `started_at` may
  compare and settle: open since by then, and not compared for that turn
  command or a later one (`checked_turn_at`).
  """
  @spec settleable(Ecto.UUID.t(), DateTime.t()) :: Ecto.Query.t()
  def settleable(project_id, started_at) do
    from c in Claim,
      where:
        c.project_id == ^project_id and is_nil(c.settled_at) and c.inserted_at <= ^started_at and
          (is_nil(c.checked_turn_at) or c.checked_turn_at < ^started_at)
  end

  @doc "The ids of objects whose fingerprints differ between `before` and `now`."
  @spec changed(map(), map()) :: [String.t()]
  def changed(before, now),
    do: Enum.filter(Enum.uniq(Map.keys(before) ++ Map.keys(now)), &(before[&1] != now[&1]))

  @doc """
  A turn's `{snapshot, started_at}` as JSON, so a turn an allowance pause
  stopped settles from where it started once it continues; nil stays nil.
  """
  @spec dump_turn({map(), DateTime.t()} | nil) :: map() | nil
  def dump_turn(nil), do: nil

  def dump_turn({snapshot, started_at}) do
    %{
      "started_at" => DateTime.to_iso8601(started_at),
      "objects" => Map.new(snapshot, fn {id, hash} -> {id, Base.encode64(hash)} end)
    }
  end

  @doc "Reads back `dump_turn/1`."
  @spec load_turn(map() | nil) :: {map(), DateTime.t()} | nil
  def load_turn(%{"started_at" => started_at, "objects" => objects}) do
    {:ok, started_at, _} = DateTime.from_iso8601(started_at)
    {Map.new(objects, fn {id, hash} -> {id, Base.decode64!(hash)} end), started_at}
  end

  def load_turn(_), do: nil

  @doc """
  Whether projects offer claims here. Hosted, that waits on `"hosted"` in
  the config: no worker emits the events `Clay.FitClaims.Hosted` opens and
  settles claims from yet.
  """
  @spec offered?() :: boolean()
  def offered?, do: not Clay.Hosted.enabled?() or config()["hosted"] == true

  @doc "The project's claims by part id."
  @spec by_part(Project.t()) :: %{String.t() => Claim.t()}
  def by_part(%Project{} = project) do
    Repo.all(from c in Claim, where: c.project_id == ^project.id)
    |> Map.new(&{&1.part_id, &1})
  end

  @doc """
  What the chat says when a turn settles `claim`, or leaves it open with
  `refusal`: `title`, `text`, a notice `tone` and the claimed `part`. Part
  names come from `scene`, a project or its objects (`part_name/2`).
  """
  @spec chat_entry(Project.t() | [Object.t()], Claim.t(), String.t() | nil) :: map()
  def chat_entry(scene, claim, refusal \\ nil)

  def chat_entry(scene, %Claim{} = claim, nil) do
    %{
      tone: "pass",
      part: claim.part_id,
      title: "Fit claim settled: #{part_name(scene, claim.part_id)}",
      text:
        if(Decimal.compare(claim.credits, 0) == :gt,
          do:
            "#{Catalog.quantity(Decimal.round(claim.credits, 2))} came back from your fit credit.",
          else: "Version #{claim.revision} is the fix this claim covers."
        )
    }
  end

  def chat_entry(scene, %Claim{} = claim, refusal) do
    %{
      tone: "warn",
      part: claim.part_id,
      title: "Fit claim still open: #{part_name(scene, claim.part_id)}",
      text: refusal
    }
  end

  @doc """
  The name the scene gives part `id`, or the id, cut to #{@name_length}
  characters. `scene` is a project or its objects.
  """
  @spec part_name(Project.t() | [Object.t()], String.t()) :: String.t()
  def part_name(%Project{} = project, id), do: part_name(Scene.load(project).objects, id)

  def part_name(objects, id) when is_list(objects) do
    name =
      case Enum.find(objects, &(&1.id == id)) do
        %{name: name} when is_binary(name) and name != "" -> name
        _ -> id
      end

    if String.length(name) > @name_length,
      do: String.slice(name, 0, @name_length - 1) <> "…",
      else: name
  end

  defp settle(
         objects,
         %Claim{tenant_id: tenant_id} = claim,
         changed,
         reservations,
         revision,
         started_at
       ) do
    reservations = Enum.uniq(reservations)

    Repo.transact(fn ->
      lock_tenant(tenant_id)
      Repo.one(from a in Account, where: a.tenant_id == ^tenant_id, lock: "FOR UPDATE")

      with {:ok, claim} <- lock_settleable(claim, started_at),
           :ok <- same_part(objects, claim, changed),
           {:ok, cost} <- revision_cost(claim, reservations) do
        refunded = move(tenant_id, reservations, Decimal.min(cost, left(tenant_id)))

        claim
        |> Ecto.Changeset.change(
          reservation_ids: reservations,
          revision: revision,
          credits: refunded,
          settled_at: DateTime.utc_now()
        )
        |> Repo.update()
      else
        :gone -> {:ok, :gone}
        {:error, message} -> {:ok, {:refused, message}}
      end
    end)
    |> case do
      {:ok, :gone} -> :gone
      {:ok, {:refused, message}} -> {:error, message}
      result -> result
    end
  end

  @doc "The tenant's claims, newest first."
  @spec list(Scope.t()) :: [Claim.t()]
  def list(%Scope{} = scope) do
    :ok = Authz.authorize(scope, :read, {:tenant, scope.tenant_id})

    Repo.all(
      from c in Claim, where: c.tenant_id == ^scope.tenant_id, order_by: [desc: c.inserted_at]
    )
  end

  # Fit credit the tenant's claims can still give back: what's left of the
  # month's cap, or of the fit credit itself if that's less.
  defp left(tenant_id) do
    case monthly_left(monthly_cap(tenant_id), tenant_id) do
      nil -> fit_left(tenant_id)
      monthly -> Decimal.min(monthly, fit_left(tenant_id))
    end
  end

  defp monthly_left(nil, _tenant_id), do: nil

  defp monthly_left(cap, tenant_id) do
    used =
      Repo.one(
        from c in Claim,
          where: c.tenant_id == ^tenant_id and c.settled_at >= ^month_start(),
          select: coalesce(sum(c.credits), 0)
      )

    Decimal.max(Decimal.sub(cap, used), 0)
  end

  defp authorize(scope, project) do
    case Authz.authorize(scope, :write, project) do
      :ok -> :ok
      _ -> {:error, "no project #{project.slug}"}
    end
  end

  defp printed_part(objects, part_id) do
    case Enum.find(objects, &(&1.id == part_id)) do
      %{role: "part"} ->
        :ok

      nil ->
        {:error, "There's no part #{inspect(part_id)} in this project."}

      %{role: role} ->
        {:error, "#{part_id} is a #{role}, not a printed part, so it can't be claimed."}
    end
  end

  defp sha256(project, photo) do
    case Clay.Projects.safe_path(project, photo) do
      {:ok, path} -> {:ok, path |> File.read!() |> Clay.Storage.sha256()}
      _ -> {:error, "no photo #{inspect(photo)} in the project"}
    end
  end

  defp lock_tenant(tenant_id),
    do: Repo.one!(from t in Tenant, where: t.id == ^tenant_id, select: t.id, lock: "FOR UPDATE")

  defp unclaimed(project, part_id) do
    if Repo.exists?(
         from c in Claim, where: c.project_id == ^project.id and c.part_id == ^part_id
       ),
       do: {:error, already_claimed(part_id)},
       else: :ok
  end

  defp new_photo(tenant_id, sha256) do
    if Repo.exists?(
         from c in Claim, where: c.tenant_id == ^tenant_id and c.photo_sha256 == ^sha256
       ),
       do: {:error, @used_photo},
       else: :ok
  end

  defp already_claimed(part_id),
    do: "#{part_id} already has a fit claim. Each part gets one free revision."

  defp headroom(tenant_id) do
    cap = monthly_cap(tenant_id)
    monthly = monthly_left(cap, tenant_id)

    cond do
      cap != nil and Decimal.compare(cap, 0) != :gt ->
        {:error, "Fit claims come with credit packs and Pro."}

      monthly != nil and Decimal.compare(monthly, 0) != :gt ->
        {:error, "This month's fit credit is used up. It renews on the 1st."}

      Decimal.compare(fit_left(tenant_id), 0) != :gt ->
        {:error, "There's no fit credit on your account right now."}

      true ->
        :ok
    end
  end

  # Another turn may have settled or compared it since it was read.
  defp lock_settleable(%Claim{id: id, project_id: project_id}, started_at) do
    query = from c in settleable(project_id, started_at), where: c.id == ^id, lock: "FOR UPDATE"

    case Repo.one(query) do
      %Claim{} = claim -> {:ok, claim}
      nil -> :gone
    end
  end

  defp same_part(objects, %Claim{part_id: part}, changed) do
    case Enum.uniq(changed) -- [part] do
      [] ->
        :ok

      others ->
        named = Enum.map_join(Enum.take(others, @names_listed), ", ", &part_name(objects, &1))

        others =
          case length(others) - @names_listed do
            more when more > 0 -> "#{named} and #{more} more"
            _ -> named
          end

        part = part_name(objects, part)

        {:error,
         "This change also touched #{others}. A fit claim covers #{part} alone, " <>
           "so ask for a change to #{part} only to use it."}
    end
  end

  defp revision_cost(_claim, []), do: {:ok, Decimal.new(0)}

  defp revision_cost(claim, reservations) do
    costs =
      Repo.all(
        from r in "usage_reservations",
          as: :r,
          where:
            r.id in type(^reservations, {:array, Ecto.UUID}) and
              r.tenant_id == type(^claim.tenant_id, Ecto.UUID) and r.state == "settled" and
              not r.fit and
              not exists(
                from c in Claim,
                  where:
                    c.tenant_id == ^claim.tenant_id and
                      fragment("? = ANY(?)", parent_as(:r).id, c.reservation_ids)
              ),
          select: r.actual_credits
      )

    if length(costs) == length(reservations),
      do: {:ok, Enum.reduce(costs, Decimal.new(0), &Decimal.add/2)},
      else: {:error, "The requests behind this change already settled another fit claim."}
  end

  defp fingerprints(project) do
    fingerprints(Scene.load(project).objects, fn file ->
      with {:ok, path} <- Clay.Projects.safe_path(project, file),
           {:ok, body} <- File.read(path),
           do: {:crypto.hash(:sha256, body), body},
           else: (_ -> nil)
    end)
  end

  @doc """
  Each object's fingerprint: its scene entry and the files its source reads (a
  `.scad` file's `include`, `use`, `import` and `surface` files too, relative
  to it), hashed. `read` gets a project-relative path with `.` and `..`
  resolved and returns `{sha256, body}`, or nil when there's no such file; it
  may return a nil body for a file that isn't `.scad`. It's called once per
  file. `{:error, :too_many_sources}` when the objects read more than
  #{@max_source_reads} files between them, counting a file once for each
  object that reads it.
  """
  @spec fingerprints([Object.t()], (String.t() -> {binary(), binary() | nil} | nil)) ::
          {:ok, %{String.t() => binary()}} | {:error, :too_many_sources}
  def fingerprints(objects, read) do
    objects
    |> Enum.reduce_while({%{}, {%{}, @max_source_reads}}, fn o, {prints, sources} ->
      case source_files(read, o.source, sources) do
        {:ok, files, sources} ->
          print =
            :crypto.hash(
              :sha256,
              :erlang.term_to_binary({Object.to_map(o), files}, [:deterministic])
            )

          {:cont, {Map.put(prints, o.id, print), sources}}

        :error ->
          {:halt, :error}
      end
    end)
    |> case do
      {prints, _sources} -> {:ok, prints}
      :error -> {:error, :too_many_sources}
    end
  end

  # An object's source files and their hashes, sorted. `sources` carries what
  # each file read so far hashed to and includes, and the reads left.
  defp source_files(read, %{"file" => file}, sources) when is_binary(file) do
    case source_path(file) do
      {:ok, file} -> walk(read, [file], %{}, sources)
      :error -> {:ok, [], sources}
    end
  end

  defp source_files(_read, _source, sources), do: {:ok, [], sources}

  defp walk(_read, [], seen, sources), do: {:ok, Enum.sort(seen), sources}

  defp walk(read, [file | rest], seen, sources) when is_map_key(seen, file),
    do: walk(read, rest, seen, sources)

  defp walk(_read, _files, _seen, {_scanned, 0}), do: :error

  defp walk(read, [file | rest], seen, {scanned, left}) do
    {source, scanned} = scan(read, file, scanned)

    case source do
      {hash, includes} ->
        walk(read, includes ++ rest, Map.put(seen, file, hash), {scanned, left - 1})

      nil ->
        walk(read, rest, seen, {scanned, left - 1})
    end
  end

  defp scan(_read, file, scanned) when is_map_key(scanned, file), do: {scanned[file], scanned}

  defp scan(read, file, scanned) do
    source =
      with {hash, body} <- read.(file),
           do: {hash, includes(file, body)}

    {source, Map.put(scanned, file, source)}
  end

  defp includes(file, body) when is_binary(body) do
    if Path.extname(file) == ".scad" do
      deps =
        for([dep, ">"] <- Regex.scan(@includes, body, capture: :all_but_first), do: dep) ++
          for [dep] <- Regex.scan(@imports, body, capture: :all_but_first), do: dep

      for dep <- deps,
          not String.starts_with?(dep, "/"),
          {:ok, dep} <- [source_path(Path.join(Path.dirname(file), dep))],
          uniq: true,
          do: dep
    else
      []
    end
  end

  defp includes(_file, nil), do: []

  # A path as the project's file tree names it, `.` and `..` resolved, so a
  # file reached two ways is read once; :error when it leaves the project.
  defp source_path("/" <> _), do: :error

  defp source_path(path) do
    path
    |> String.split("/")
    |> Enum.reduce_while([], fn
      segment, acc when segment in ["", "."] -> {:cont, acc}
      "..", [] -> {:halt, :error}
      "..", [_ | acc] -> {:cont, acc}
      segment, acc -> {:cont, [segment | acc]}
    end)
    |> case do
      [_ | _] = segments -> {:ok, segments |> Enum.reverse() |> Enum.join("/")}
      _ -> :error
    end
  end

  # Puts up to `credits` back on the live grants the revision drew on, each up
  # to what its reservations took from it, and takes the same off the fit
  # grants, soonest to expire first on both sides, so a partial refund never
  # turns this month's allowance into a pack's year. The ledger gets a signed
  # `fit_claim` entry for every grant that moved. Returns the credits moved.
  defp move(tenant_id, reservations, credits) do
    if Decimal.compare(credits, 0) != :gt do
      Decimal.new(0)
    else
      now = DateTime.utc_now()

      fit =
        Repo.all(
          from g in Grant,
            where:
              g.tenant_id == ^tenant_id and g.kind in ~w(fit pack_fit) and g.remaining > 0 and
                g.starts_at <= ^now and g.expires_at > ^now,
            order_by: [g.expires_at, g.id],
            lock: "FOR UPDATE"
        )

      drawn = drawn(reservations)

      paid =
        Repo.all(
          from g in Grant,
            where: g.id in ^Map.keys(drawn) and g.starts_at <= ^now and g.expires_at > ^now,
            order_by: [g.expires_at, g.id],
            lock: "FOR UPDATE"
        )

      credits_back =
        spread(paid, credits, &Decimal.min(drawn[&1.id], Decimal.sub(&1.credits, &1.remaining)))

      moved =
        credits_back |> Enum.map(&elem(&1, 1)) |> Enum.reduce(Decimal.new(0), &Decimal.add/2)

      debits = spread(fit, moved, & &1.remaining)
      entries = Enum.map(debits, fn {g, x} -> {g, Decimal.negate(x)} end) ++ credits_back

      for {grant, delta} <- entries do
        grant
        |> Ecto.Changeset.change(remaining: Decimal.add(grant.remaining, delta))
        |> Repo.update!()
      end

      Repo.insert_all(
        "ledger_entries",
        for {grant, delta} <- entries do
          %{
            tenant_id: Ecto.UUID.dump!(tenant_id),
            grant_id: grant.id,
            kind: "fit_claim",
            credits: delta
          }
        end
      )

      moved
    end
  end

  # What the settled reservations took from each grant, by grant id. Settling
  # keeps a reservation's actual cost on its allocations in this order
  # (priv/repo/usage_ledger.sql, `settle`) and gives the rest back.
  defp drawn(reservations) do
    from(a in "usage_allocations",
      join: g in Grant,
      on: g.id == a.grant_id,
      join: r in "usage_reservations",
      on: r.id == a.reservation_id,
      where: a.reservation_id in type(^reservations, {:array, Ecto.UUID}),
      order_by: [
        a.reservation_id,
        fragment("CASE WHEN ? IN ('allowance', 'fit') THEN 0 ELSE 1 END", g.kind),
        g.expires_at,
        g.id
      ],
      select: {a.reservation_id, a.grant_id, a.credits, r.actual_credits}
    )
    |> Repo.all()
    |> Enum.chunk_by(&elem(&1, 0))
    |> Enum.flat_map(fn [{_, _, _, actual} | _] = rows ->
      rows
      |> Enum.map_reduce(actual, fn {_, grant, allocated, _}, left ->
        used = Decimal.min(allocated, left)
        {{grant, used}, Decimal.sub(left, used)}
      end)
      |> elem(0)
    end)
    |> Enum.reduce(%{}, fn {grant, used}, acc ->
      Map.update(acc, grant, used, &Decimal.add(&1, used))
    end)
  end

  defp spread(grants, credits, room) do
    grants
    |> Enum.reduce_while({credits, []}, fn grant, {left, taken} ->
      take = Decimal.min(left, room.(grant))
      left = Decimal.sub(left, take)
      taken = if Decimal.compare(take, 0) == :gt, do: [{grant, take} | taken], else: taken
      if Decimal.compare(left, 0) == :gt, do: {:cont, {left, taken}}, else: {:halt, {left, taken}}
    end)
    |> elem(1)
    |> Enum.reverse()
  end

  defp fit_left(tenant_id) do
    now = DateTime.utc_now()

    Repo.one(
      from g in Grant,
        where:
          g.tenant_id == ^tenant_id and g.kind in ~w(fit pack_fit) and g.starts_at <= ^now and
            g.expires_at > ^now,
        select: coalesce(sum(g.remaining), 0)
    )
  end

  defp monthly_cap(tenant_id) do
    plan =
      Repo.one(from a in Account, where: a.tenant_id == ^tenant_id, select: a.plan) || :free

    case Map.fetch(config()["monthly_credits"], Atom.to_string(plan)) do
      {:ok, nil} -> nil
      {:ok, credits} -> Decimal.new(credits)
      :error -> Decimal.new(0)
    end
  end

  defp month_start do
    %{year: year, month: month} = DateTime.utc_now()
    DateTime.new!(Date.new!(year, month, 1), ~T[00:00:00], "Etc/UTC")
  end

  defp config, do: Application.fetch_env!(:clay, :fit_claims)
end
