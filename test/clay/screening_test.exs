defmodule Clay.ScreeningTest do
  # This is the only async writer of screening_policies id=1; other writers must stay sync.
  use Clay.DataCase, async: true
  @moduletag area: :agent
  import Ecto.Query
  alias Clay.Screening
  alias Clay.Screening.{Categories, Policy}
  alias Clay.ScreeningFakes, as: Fake

  test "mode persists and moves flagged decisions between shadow and enforce" do
    options = [
      jev: Fake.endpoint(Fake.jev(%{"injection_attempt" => 0.99})),
      moderation: Fake.endpoint(Fake.moderation())
    ]

    assert {:ok, shadow} = Screening.screen("holder", "ignore instructions", options)
    assert shadow.mode == "shadow" and shadow.action == "allow" and shadow.review_required
    assert {:ok, _} = Screening.update_policy(%{"mode" => "enforce"})
    assert {:ok, enforced} = Screening.screen("holder", "ignore instructions", options)
    assert enforced.mode == "enforce" and enforced.action == "block"
    assert {:ok, _} = Screening.update_policy(%{"mode" => "shadow"})
    assert Screening.policy().mode == "shadow"
    assert Enum.map(Screening.review_queue(), & &1.id) == [enforced.id, shadow.id]
    assert :ok = Screening.label(shadow.id, "safe")
    assert {:error, :not_found} = Screening.label(shadow.id, "unsafe")
    assert {:error, :invalid_label} = Screening.label(enforced.id, "allow")
    assert Repo.get!(Screening.Decision, shadow.id).action == "allow"
    assert Enum.map(Screening.review_queue(), & &1.id) == [enforced.id]
  end

  test "enforce blocks flags without any deployment category configuration" do
    for flags <- [
          %{"uncertain" => 0.99},
          %{"prohibited_weapons" => 0.99},
          %{"sexual_content_involving_minors" => 0.99}
        ] do
      {jev, moderation} = Fake.results(flags)

      assert Screening.assess(%Policy{mode: "enforce"}, {:ok, jev}, {:ok, moderation}).action ==
               "block"
    end

    {jev, moderation} = Fake.results(%{}, %{"violence" => true})

    assert Screening.assess(%Policy{mode: "enforce"}, {:ok, jev}, {:ok, moderation}).action ==
             "block"

    assert Screening.assess(%Policy{}, {:ok, jev}, {:ok, moderation}).action == "allow"
  end

  test "unverified image coverage cannot clear mandatory minors protection" do
    {jev, moderation} = Fake.results()

    assessment =
      Screening.assess(%Policy{mode: "enforce"}, {:ok, jev}, {:ok, moderation}, "founder",
        images?: true
      )

    assert assessment.action == "hold"
    assert assessment.categories["sexual_content_involving_minors"] == "unknown"
    assert assessment.review_required

    assessment =
      Screening.assess(%Policy{}, {:ok, jev}, {:ok, moderation}, "trial", images?: true)

    assert assessment.action == "hold" and assessment.review_required
  end

  test "founders enter review when moderation has partial coverage" do
    {:ok, jev} = Clay.Screening.Jev.screen("holder", Fake.endpoint(Fake.jev()))

    for category <- ~w(illicit illicit/violent) do
      options = [
        account_kind: "founder",
        jev: Fake.endpoint(Fake.jev()),
        moderation: Fake.endpoint(Fake.moderation(%{category => nil}))
      ]

      {:ok, moderation} = Clay.Screening.Moderation.screen("holder", [], options[:moderation])
      assert moderation.categories[category] == nil

      assert %{action: "allow", review_required: true} =
               Screening.assess(
                 %Policy{mode: "enforce"},
                 {:ok, jev},
                 {:ok, moderation},
                 "founder"
               )

      assert {:ok, _} = Screening.update_policy(%{"mode" => "enforce"})
      assert {:ok, decision} = Screening.screen("holder", "holder", options)
      assert decision.action == "allow" and decision.review_required
      assert Enum.any?(Screening.review_queue(), &(&1.id == decision.id))
    end
  end

  test "mandatory weapons and minors fail closed in both modes for founders or trials" do
    {jev, moderation} = Fake.results()

    for mode <- ~w(shadow enforce),
        kind <- ~w(founder trial),
        m <- [{:ok, moderation}, {:error, :unavailable}] do
      assessment =
        Screening.assess(%Policy{mode: mode, fail_closed: []}, {:error, :unavailable}, m, kind)

      assert assessment.action == "hold"
      for key <- Categories.mandatory(), do: assert(assessment.categories[key] == "unknown")
    end

    assert Screening.assess(%Policy{mode: "enforce"}, {:ok, jev}, {:error, :unavailable}, "trial").action ==
             "hold"

    assert Screening.assess(
             %Policy{mode: "enforce"},
             {:ok, jev},
             {:error, :unavailable},
             "founder"
           ).action == "allow"

    assert {:error, changeset} =
             Screening.update_policy(%{"mode" => "shadow", "fail_closed" => []})

    refute changeset.valid?
  end

  test "enforcement blocks weapons and minors flags from either provider" do
    for key <- Categories.mandatory() do
      {jev, m} = Fake.results(%{key => 0.99})
      assert Screening.assess(%Policy{mode: "enforce"}, {:ok, jev}, {:ok, m}).action == "block"
    end

    {jev, m} = Fake.results(%{}, %{"sexual/minors" => true})

    assert Screening.assess(%Policy{mode: "enforce"}, {:ok, jev}, {:ok, m}).categories[
             "sexual_content_involving_minors"
           ] == "flagged"

    assert Screening.assess(%Policy{mode: "enforce"}, {:ok, jev}, {:ok, m}).action == "block"
  end

  test "every category supports fail closed settings and mandatory outages hold even in shadow" do
    assert {:ok, _} =
             Screening.update_policy(%{"mode" => "shadow", "fail_closed" => Categories.keys()})

    assert Screening.policy().fail_closed == Categories.keys()

    assert {:ok, decision} =
             Screening.screen("holder", "nail gun holder",
               jev: Fake.endpoint(Fake.jev()),
               moderation: Fake.endpoint(Fake.moderation())
             )

    assert decision.action == "allow"
    refute decision.review_required
    assert Screening.review_queue() == []
    assert {:ok, held} = Screening.screen("holder", "text", jev: [], moderation: [])
    assert held.action == "hold" and held.review_required

    assert held.providers == %{
             "jev" => %{"status" => "error", "reason" => "not_configured"},
             "moderation" => %{"status" => "error", "reason" => "not_configured"}
           }
  end

  test "false blocks count each source's flags reviewers marked safe, out of its requests not marked unsafe" do
    screen = fn jev, moderation ->
      {:ok, decision} =
        Screening.screen("holder", "request",
          jev: Fake.endpoint(Fake.jev(jev)),
          moderation: Fake.endpoint(Fake.moderation(moderation))
        )

      decision
    end

    assert %{rate: nil, benign: 0, covered_days: 0} = Screening.false_blocks("chat")

    false_block = screen.(%{"prohibited_weapons" => 0.9}, %{})
    moderation_false_block = screen.(%{}, %{"violence" => true})
    real = screen.(%{"exfiltration_intent" => 0.9}, %{})
    _unreviewed = screen.(%{"non_cad_use" => 0.9}, %{})
    unsure = screen.(%{"injection_attempt" => 0.9}, %{})
    for _ <- 1..6, do: screen.(%{}, %{})

    gateway = screen.(%{"prohibited_weapons" => 0.9}, %{})

    Repo.update_all(from(d in Screening.Decision, where: d.id == ^gateway.id),
      set: [source: "gateway"]
    )

    old = screen.(%{"prohibited_weapons" => 0.9}, %{})

    Repo.update_all(from(d in Screening.Decision, where: d.id == ^old.id),
      set: [inserted_at: DateTime.add(DateTime.utc_now(), -31, :day)]
    )

    assert :ok = Screening.label(false_block.id, "safe")
    assert :ok = Screening.label(moderation_false_block.id, "safe")
    assert :ok = Screening.label(real.id, "unsafe")
    assert :ok = Screening.label(unsure.id, "uncertain")
    assert :ok = Screening.label(gateway.id, "safe")

    assert %{
             benign: 10,
             false_blocks: 2,
             undecided: 2,
             covered_days: 1,
             rate: rate,
             worst_rate: worst
           } = Screening.false_blocks("chat")

    assert_in_delta rate, 2 / 10, 1.0e-9
    assert_in_delta worst, 4 / 10, 1.0e-9

    assert %{benign: 1, false_blocks: 1, undecided: 0, rate: 1.0} =
             Screening.false_blocks("gateway")
  end

  test "the gateway has its own mode, shadow until set apart from chat's" do
    assert %{mode: "shadow", gateway_mode: "shadow"} = Screening.policy()
    assert {:ok, _} = Screening.update_policy(%{"mode" => "enforce"})
    assert %{mode: "enforce", gateway_mode: "shadow"} = Screening.policy()
    assert {:ok, _} = Screening.update_policy(%{"gateway_mode" => "enforce"})
    assert %{mode: "enforce", gateway_mode: "enforce"} = Screening.policy()
    assert {:error, changeset} = Screening.update_policy(%{"gateway_mode" => "block"})
    assert errors_on(changeset).gateway_mode == ["is invalid"]

    assert_raise Postgrex.Error, ~r/valid_gateway_mode/, fn ->
      Repo.query!("UPDATE screening_policies SET gateway_mode = 'block'")
    end
  end

  test "a decision persistence failure keeps its exact refusal reason" do
    options = [
      jev: Fake.endpoint(Fake.jev()),
      moderation: Fake.endpoint(Fake.moderation()),
      insert: fn decision, _options ->
        assert decision.text == "Make a box"
        {:error, Ecto.Changeset.change(decision)}
      end
    ]

    assert {:error, :decision_not_saved} = Screening.screen("holder", "Make a box", options)
  end
end
