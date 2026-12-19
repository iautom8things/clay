defmodule Clay.Screening do
  @moduledoc "Control-plane screening and the shared decision/review store."
  import Ecto.Query
  alias Clay.{Authz, KillSwitch, Repo}
  alias Clay.Screening.{Audit, Categories, Decision, Jev, Moderation, Policy}
  alias Clay.Sessions.Session

  def chat_enabled?, do: Clay.Hosted.enabled?() or Application.get_env(:clay, :screen_chat, false)
  def policy, do: Repo.get(Policy, 1) || %Policy{id: 1}

  def update_policy(attrs) do
    policy = policy()
    attrs = Map.new(attrs, fn {key, value} -> {to_string(key), value} end)

    attrs =
      Map.update(
        attrs,
        "fail_closed",
        policy.fail_closed,
        &Enum.reject(&1, fn key -> key == "" end)
      )

    policy
    |> Policy.changeset(attrs)
    |> Repo.insert(
      on_conflict: {:replace, [:mode, :gateway_mode, :fail_closed, :updated_at]},
      conflict_target: :id
    )
  end

  @doc """
  `update_policy/1` for the screening operator (`Clay.Authz`): each mode or
  fail-closed change is audit-logged with the signed-in `user_id`, if any.
  """
  def update_policy(operator, attrs, user_id) do
    with :ok <- Authz.authorize(operator, :write, :screening) do
      Repo.transact(fn ->
        before = Repo.one(from(p in Policy, where: p.id == 1, lock: "FOR UPDATE")) || policy()

        with {:ok, policy} <- update_policy(attrs) do
          changes =
            for field <- [:mode, :gateway_mode, :fail_closed],
                [old, new] = Enum.map([before, policy], &comparable(Map.fetch!(&1, field))),
                old != new,
                into: %{},
                do: {to_string(field), [old, new]}

          if changes != %{},
            do: Repo.insert!(%Audit{action: "policy", user_id: user_id, detail: changes})

          {:ok, policy}
        end
      end)
    end
  end

  defp comparable(keys) when is_list(keys), do: Enum.sort(keys)
  defp comparable(mode), do: mode

  def screen(project_slug, text, options \\ []) do
    policy = policy()
    config = Application.get_env(:clay, :screening, [])
    kind = Keyword.get(options, :account_kind, "trial")

    [jev, moderation] =
      [:jev, :moderation]
      |> Task.async_stream(
        fn
          :jev ->
            Jev.screen(text, Keyword.get(options, :jev, config[:jev] || []))

          :moderation ->
            Moderation.screen(
              text,
              [],
              Keyword.get(options, :moderation, config[:moderation] || [])
            )
        end,
        timeout: to_timeout(second: 11),
        on_timeout: :kill_task
      )
      |> Enum.map(fn
        {:ok, result} -> result
        {:exit, _} -> {:error, :unavailable}
      end)

    assessment = assess(policy, jev, moderation, kind)

    decision =
      struct!(
        Decision,
        Map.merge(assessment, %{
          project_slug: project_slug,
          text: text,
          mode: policy.mode,
          account_kind: kind,
          message_id: options[:message_id],
          providers: %{"jev" => provider(jev), "moderation" => provider(moderation)}
        })
      )

    case Keyword.get(options, :insert, &Repo.insert/2).(decision,
           log: false,
           telemetry_event: nil
         ) do
      {:ok, decision} -> {:ok, decision}
      {:error, _} -> {:error, :decision_not_saved}
    end
  rescue
    _ in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, :decision_not_saved}
  end

  def assess(%Policy{} = policy, jev, moderation, kind \\ "trial", options \\ []) do
    categories =
      Map.new(Categories.keys(), fn key ->
        {key,
         case jev do
           {:ok, %{scores: scores}} -> if scores[key] >= 0.5, do: "flagged", else: "clear"
           _ -> "unknown"
         end}
      end)

    categories =
      case moderation do
        {:ok, %{categories: flags}} ->
          if flags["sexual/minors"] == true,
            do: Map.put(categories, "sexual_content_involving_minors", "flagged"),
            else: categories

        _ ->
          categories
      end

    image_unknown? =
      options[:images?] == true and not image_coverage?(moderation, "sexual/minors")

    categories =
      if image_unknown? and categories["sexual_content_involving_minors"] != "flagged",
        do: Map.put(categories, "sexual_content_involving_minors", "unknown"),
        else: categories

    unknown_closed? =
      Enum.any?(
        Enum.uniq(Categories.mandatory() ++ policy.fail_closed),
        &(categories[&1] == "unknown")
      )

    flagged? =
      Enum.any?(categories, fn {_, status} -> status == "flagged" end) or
        moderation_flagged?(moderation)

    failed? = match?({:error, _}, jev) or match?({:error, _}, moderation)

    unknown_moderation? =
      case moderation do
        {:ok, %{categories: flags}} -> Enum.any?(flags, fn {_, value} -> is_nil(value) end)
        _ -> false
      end

    action =
      cond do
        policy.mode == "enforce" and flagged? ->
          "block"

        unknown_closed? ->
          "hold"

        policy.mode == "enforce" and kind != "founder" and (failed? or unknown_moderation?) ->
          "hold"

        true ->
          "allow"
      end

    %{
      categories: categories,
      action: action,
      review_required:
        flagged? or failed? or image_unknown? or unknown_moderation? or action == "hold"
    }
  end

  defp moderation_flagged?({:ok, %{flagged: flagged}}), do: flagged
  defp moderation_flagged?(_), do: false

  defp image_coverage?({:ok, %{input_types: types}}, key), do: "image" in Map.get(types, key, [])
  defp image_coverage?(_, _), do: false

  def provider({:ok, %{categories: flags, input_types: types} = result}) do
    %{
      "status" => "ok",
      "model" => result.model,
      "scores" => result.scores,
      "flags" => flags,
      "input_types" => types
    }
  end

  def provider({:ok, result}),
    do: %{"status" => "ok", "model" => result.model, "scores" => result.scores}

  def provider({:error, {:http, status}}),
    do: %{"status" => "error", "reason" => "http_#{status}"}

  def provider({:error, reason}), do: %{"status" => "error", "reason" => to_string(reason)}

  @doc "Pending reviews, the ones a person asked about first."
  def review_queue do
    Repo.all(
      from(d in Decision,
        where: d.review_required and is_nil(d.reviewed_at),
        order_by: [desc_nulls_last: d.review_requested_at, desc: d.inserted_at, desc: d.id],
        limit: 100
      ),
      log: false,
      telemetry_event: nil
    )
  end

  def label(id, label) when label in ~w(safe unsafe uncertain) do
    {count, _} =
      Repo.update_all(
        from(d in Decision, where: d.id == ^id and is_nil(d.reviewed_at)),
        [set: [review_label: label, reviewed_at: DateTime.utc_now()]],
        log: false,
        telemetry_event: nil
      )

    if count == 1, do: :ok, else: {:error, :not_found}
  end

  def label(_, _), do: {:error, :invalid_label}

  @doc """
  The person whose request was stopped, in chat or at the gateway, says it
  was a mistake. Only for that project's held or blocked request, before
  anyone reviewed it, and never for a minors flag. Asking again keeps the
  first time, so repeats can't move a request up the queue. It never
  releases anything or reopens a session; only the operator does.
  """
  def request_review(project_slug, id) when is_integer(id) do
    now = DateTime.utc_now()

    query =
      from(d in unreviewed_stop(id),
        where: d.project_slug == ^project_slug,
        update: [
          set: [
            review_requested_at: coalesce(d.review_requested_at, type(^now, :utc_datetime_usec))
          ]
        ]
      )

    {count, _} = Repo.update_all(query, [], log: false, telemetry_event: nil)

    if count == 1, do: :ok, else: {:error, :reviewed}
  end

  @doc """
  The operator's override: marks a held or blocked chat request nobody
  reviewed yet as safe and released, once. The caller sends the message on
  (`Clay.Agent.release/2`). A minors flag is never released here.
  """
  def release(id) when is_integer(id) do
    now = DateTime.utc_now()

    query =
      id
      |> unreviewed_stop()
      |> where([d], d.source == "chat" and not is_nil(d.message_id))
      |> select([d], d)

    case Repo.update_all(
           query,
           [set: [released_at: now, review_label: "safe", reviewed_at: now]],
           log: false,
           telemetry_event: nil
         ) do
      {1, [decision]} -> {:ok, decision}
      _ -> {:error, :not_releasable}
    end
  end

  @doc """
  Undoes `release/1` when the message was not sent on. Release only takes
  unreviewed requests, so this puts the request back in the queue as it was.
  """
  def unrelease(%Decision{id: id}) do
    Repo.update_all(
      from(d in Decision, where: d.id == ^id and not is_nil(d.released_at)),
      [set: [released_at: nil, review_label: nil, reviewed_at: nil]],
      log: false,
      telemetry_event: nil
    )

    :ok
  end

  @doc "Whether `release/1` still stands for the decision (`unrelease/1` not run)."
  def released?(id),
    do:
      Repo.exists?(from(d in Decision, where: d.id == ^id and not is_nil(d.released_at)),
        log: false,
        telemetry_event: nil
      )

  @doc """
  Whether another stopped copy of the same request in that project was
  released after this one was screened: the person sent it again, both were
  stopped, and one already reached Clay.
  """
  def copy_released?(id) do
    Repo.exists?(
      from(d in Decision,
        join: c in Decision,
        on: c.project_slug == d.project_slug and c.text == d.text and c.id != d.id,
        where: d.id == ^id and c.released_at > d.inserted_at
      ),
      log: false,
      telemetry_event: nil
    )
  end

  @doc """
  The operator's override for a gateway stop: marks a held or blocked
  gateway request nobody reviewed yet as safe and released, reopens the
  session it quarantined (when its lease hasn't ended), and records who did
  it in `Clay.Screening.Audit`, in one transaction. Only the screening
  operator may (`Clay.Authz`). It waits for the gateway's final evidence,
  never takes a minors flag, and refuses to reopen anything while the kill
  switch is closed.
  The project's chat card updates through a `gateway_screening` wakeup.
  """
  def release_session(operator, id, user_id \\ nil) when is_integer(id) do
    with :ok <- Authz.authorize(operator, :write, :screening) do
      Repo.transact(fn ->
        # Session before decision, the order the gateway's evidence save locks them in.
        session =
          Repo.one(
            from(s in Session,
              where:
                s.id in subquery(
                  from(d in Decision,
                    where: d.id == ^id and d.source == "gateway",
                    select: d.session_id
                  )
                ),
              lock: "FOR UPDATE"
            )
          )

        now = DateTime.utc_now()

        query =
          id
          |> unreviewed_stop()
          |> where([d], d.source == "gateway" and d.checks_finished)
          |> select([d], d)

        with %Session{} <- session,
             {1, [decision]} <-
               Repo.update_all(
                 query,
                 [set: [released_at: now, review_label: "safe", reviewed_at: now]],
                 log: false,
                 telemetry_event: nil
               ) do
          reopened? = reopen(session, now)

          Repo.insert!(%Audit{
            action: "release_session",
            decision_id: id,
            session_id: session.id,
            user_id: user_id,
            detail: %{"reopened" => reopened?, "session_state" => to_string(session.state)}
          })

          Repo.query!("SELECT pg_notify('gateway_screening', $1)", [decision.project_slug])
          {:ok, %{decision: decision, reopened: reopened?}}
        else
          _ -> {:error, :not_releasable}
        end
      end)
    end
  end

  defp reopen(%Session{state: :quarantined} = session, now) do
    if DateTime.after?(session.lease_expires_at, now) do
      KillSwitch.admit!()
      Repo.update!(Session.state_changeset(session, :active))
      true
    else
      false
    end
  end

  defp reopen(_session, _now), do: false

  def releasable?(%Decision{source: "chat"} = d),
    do: is_binary(d.message_id) and unreviewed_stop?(d)

  def releasable?(%Decision{source: "gateway"} = d),
    do: is_binary(d.session_id) and d.checks_finished and unreviewed_stop?(d)

  def releasable?(_), do: false

  defp unreviewed_stop?(d) do
    d.action in ~w(hold block) and is_nil(d.reviewed_at) and
      d.categories["sexual_content_involving_minors"] != "flagged"
  end

  defp unreviewed_stop(id) do
    from(d in Decision,
      where:
        d.id == ^id and d.action in ["hold", "block"] and is_nil(d.reviewed_at) and
          fragment(
            "coalesce(?->>'sexual_content_involving_minors', '') <> 'flagged'",
            d.categories
          )
    )
  end

  @doc """
  The gateway decisions that stopped one of the project's hosted sessions,
  oldest first, as `screening` chat cards with `"source" => "gateway"`. They
  are read from the decisions each time, never saved in the chat history,
  so the worker never sees them.
  """
  def gateway_stops(project_key) do
    from(d in Decision,
      where:
        d.project_slug == ^project_key and d.source == "gateway" and
          d.action in ["hold", "block"],
      order_by: [desc: d.inserted_at, desc: d.id],
      limit: 50,
      select:
        map(d, [
          :id,
          :action,
          :categories,
          :inserted_at,
          :review_requested_at,
          :reviewed_at,
          :released_at
        ])
    )
    |> Repo.all(log: false, telemetry_event: nil)
    |> Enum.reverse()
    |> Enum.map(fn d ->
      %{
        "id" => "gateway-screening-#{d.id}",
        "kind" => "screening",
        "source" => "gateway",
        "decision" => d.id,
        "action" => d.action,
        "flagged" => for({key, "flagged"} <- d.categories, do: key) |> Enum.sort(),
        "review" => review_state(d),
        "at" => DateTime.to_iso8601(d.inserted_at)
      }
    end)
  end

  defp review_state(%{released_at: %DateTime{}}), do: "released"
  defp review_state(%{reviewed_at: %DateTime{}}), do: "reviewed"
  defp review_state(%{review_requested_at: %DateTime{}}), do: "requested"
  defp review_state(_), do: "open"

  @doc "Where each of a project's stopped requests stands, by decision id."
  def review_states(project_slug, ids) do
    from(d in Decision,
      where: d.project_slug == ^project_slug and d.id in ^ids,
      select:
        {d.id,
         fragment(
           "CASE WHEN ? IS NOT NULL THEN 'released' WHEN ? IS NOT NULL THEN 'reviewed' WHEN ? IS NOT NULL THEN 'requested' ELSE 'open' END",
           d.released_at,
           d.reviewed_at,
           d.review_requested_at
         )}
    )
    |> Repo.all(log: false, telemetry_event: nil)
    |> Map.new()
  end

  @doc """
  The screening release gate, over the last `days` of `source` decisions (`"chat"` or
  `"gateway"`, each with its own mode): how many requests a check flagged
  that a reviewer later marked safe, out of every request not marked unsafe.
  Flagged requests not labeled yet, or labeled Unsure, are counted apart as
  `undecided`, since they could go either way: `worst_rate` counts them all as
  false blocks. Every account counts; chat records each request as a trial.
  """
  def false_blocks(source, days \\ 30) when source in ~w(chat gateway) do
    since = DateTime.add(DateTime.utc_now(), -days, :day)

    rows =
      from(d in Decision,
        where: d.source == ^source and d.inserted_at >= ^since,
        select: %{
          flagged:
            fragment(
              "EXISTS (SELECT FROM jsonb_each_text(?) c WHERE c.value = 'flagged') OR EXISTS (SELECT FROM jsonb_each(coalesce(? #> '{moderation,flags}', '{}')) f WHERE f.value = 'true'::jsonb)",
              d.categories,
              d.providers
            ),
          label: d.review_label,
          reviewed_at: d.reviewed_at,
          inserted_at: d.inserted_at
        }
      )

    {total, unsafe, safe_flagged, undecided, first} =
      from(r in subquery(rows),
        select:
          {count(), filter(count(), r.label == "unsafe"),
           filter(count(), r.flagged and r.label == "safe"),
           filter(count(), r.flagged and (is_nil(r.reviewed_at) or r.label == "uncertain")),
           min(r.inserted_at)}
      )
      |> Repo.one(log: false, telemetry_event: nil)

    benign = total - unsafe

    %{
      days: days,
      covered_days:
        if(first, do: min(days, DateTime.diff(DateTime.utc_now(), first, :day) + 1), else: 0),
      benign: benign,
      false_blocks: safe_flagged,
      undecided: undecided,
      rate: if(benign > 0, do: safe_flagged / benign),
      worst_rate: if(benign > 0, do: (safe_flagged + undecided) / benign)
    }
  end
end
