defmodule Clay.Gateway.Screening do
  @moduledoc "Screens capability input alongside upstream delivery and saves review evidence."
  alias Clay.Gateway.{InputDelta, Repo}
  alias Clay.Screening.{Jev, Moderation, Policy}

  def run(reservation, body, client) do
    with {:ok, %{rows: [[settings]]}} when is_map(settings) <-
           Repo.query("SELECT public.screen_request($1::uuid)", [Ecto.UUID.dump!(reservation.id)]) do
      policy = %Policy{mode: settings["mode"], fail_closed: settings["fail_closed"]}
      policy_hash = Clay.Gateway.Shapes.hash([policy.mode, policy.fail_closed])

      previous = if settings["policy_hash"] == policy_hash, do: settings["hashes"], else: []

      delta =
        InputDelta.extract(body, previous)
        |> Map.put(:policy_hash, policy_hash)

      if delta.text == "" and delta.images == [] do
        save(reservation, delta, settings, %{
          categories: %{},
          providers: %{},
          action: "allow",
          review_required: false,
          complete: true,
          checks_finished: true
        })
      else
        check(reservation, delta, settings, policy, client)
      end
    else
      _ -> {:error, :screening_unavailable}
    end
  rescue
    _ -> {:error, :screening_unavailable}
  end

  defp check(reservation, delta, settings, policy, client) do
    config = Application.get_env(:clay, :screening, [])

    results =
      [:jev, :moderation]
      |> Task.async_stream(
        fn provider ->
          result =
            case provider do
              :jev ->
                Jev.screen(delta.text, config[:jev] || [])

              :moderation ->
                Moderation.screen(delta.text, delta.images, config[:moderation] || [])
            end

          {provider, result}
        end,
        ordered: false,
        timeout: to_timeout(second: 11),
        on_timeout: :kill_task
      )
      |> Enum.reduce(%{}, fn
        {:ok, {provider, result}}, results ->
          results = Map.put(results, provider, result)
          assessment = assessment(policy, results, settings, delta)

          if assessment.action == "block" do
            assessment = Map.put(assessment, :checks_finished, false)
            save_and_cut(reservation, delta, settings, assessment, client)
          end

          results

        {:exit, _}, results ->
          results
      end)

    assessment = policy |> assessment(results, settings, delta) |> Map.put(:checks_finished, true)
    save_and_cut(reservation, delta, settings, assessment, client)
  end

  defp assessment(policy, results, settings, delta) do
    jev = Map.get(results, :jev, {:error, :unavailable})
    moderation = Map.get(results, :moderation, {:error, :unavailable})

    Clay.Screening.assess(policy, jev, moderation, settings["account_kind"],
      images?: delta.images != []
    )
    |> Map.put(:providers, %{
      "jev" => Clay.Screening.provider(jev),
      "moderation" => Clay.Screening.provider(moderation)
    })
    |> Map.put(:complete, match?({:ok, _}, jev) and match?({:ok, _}, moderation))
  end

  defp save_and_cut(reservation, delta, settings, assessment, client) do
    result = save(reservation, delta, settings, assessment)

    if assessment.action in ~w(block hold) do
      send(client, {:gateway_screened, assessment.action})
    end

    result
  end

  defp save(reservation, delta, settings, assessment) do
    evidence =
      Map.merge(assessment, %{
        text: delta.text,
        hashes: delta.hashes,
        policy_hash: delta.policy_hash,
        image_count: length(delta.images),
        mode: settings["mode"],
        account_kind: settings["account_kind"]
      })

    case Repo.query(
           "SELECT public.record_screen_decision($1::uuid, $2::jsonb)",
           [Ecto.UUID.dump!(reservation.id), evidence],
           log: false,
           telemetry_event: nil
         ) do
      {:ok, _} -> :ok
      _ -> {:error, :decision_not_saved}
    end
  end
end
