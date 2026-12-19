defmodule Clay.Gateway.LimitsTest do
  use Clay.TestCase, async: true
  @moduletag area: :runner
  alias Clay.Gateway.Limits

  test "concurrent requests share one capability bucket, and other capabilities have their own allowance" do
    limiter = start_supervised!({Limits, name: nil, clock: fn -> 0 end})

    results =
      1..30
      |> Task.async_stream(fn _ -> Limits.check("session", :connect, limiter) end,
        timeout: :infinity
      )
      |> Enum.map(fn {:ok, result} -> result end)

    assert Enum.count(results, &(&1 == :ok)) == 12
    assert Enum.count(results, &(&1 == {:error, :rate_limited})) == 18
    assert :ok = Limits.check("other-session", :connect, limiter)
  end

  test "buckets refill with elapsed time, keep action budgets separate, and cap memory" do
    clock = start_supervised!({Agent, fn -> 0 end})

    limiter =
      start_supervised!(
        {Limits, name: nil, clock: fn -> Agent.get(clock, & &1) end, max_buckets: 2}
      )

    for _ <- 1..12, do: assert(:ok = Limits.check("session", :connect, limiter))
    assert {:error, :rate_limited} = Limits.check("session", :connect, limiter)
    assert :ok = Limits.check("session", :frame, limiter)
    assert {:error, :rate_limited} = Limits.check("other-session", :connect, limiter)
    Agent.update(clock, fn _ -> to_timeout(second: 5) end)
    assert :ok = Limits.check("session", :connect, limiter)
    assert {:error, :rate_limited} = Limits.check("session", :connect, limiter)
    Agent.update(clock, fn _ -> to_timeout(minute: 3) end)
    send(limiter, :sweep)
    assert :ok = Limits.check("other-session", :connect, limiter)
  end

  test "the BYO screening allowance refills over an hour and idle sweeps never reset it" do
    clock = start_supervised!({Agent, fn -> 0 end})
    limiter = start_supervised!({Limits, name: nil, clock: fn -> Agent.get(clock, & &1) end})

    for _ <- 1..300, do: assert(:ok = Limits.check("tenant", :byo_screening, limiter))
    assert {:error, :rate_limited} = Limits.check("tenant", :byo_screening, limiter)
    assert :ok = Limits.check("other-tenant", :byo_screening, limiter)

    Agent.update(clock, fn _ -> to_timeout(minute: 3) end)
    send(limiter, :sweep)
    for _ <- 1..15, do: assert(:ok = Limits.check("tenant", :byo_screening, limiter))
    assert {:error, :rate_limited} = Limits.check("tenant", :byo_screening, limiter)

    Agent.update(clock, fn _ -> to_timeout(minute: 3) + to_timeout(hour: 1) end)
    send(limiter, :sweep)
    assert %{buckets: buckets} = :sys.get_state(limiter)
    assert buckets == %{}
    for _ <- 1..300, do: assert(:ok = Limits.check("tenant", :byo_screening, limiter))
  end

  test "transport message limit counts UTF-8 bytes at the boundary" do
    assert :ok = Limits.message(String.duplicate("x", 131_072))
    assert {:error, :frame_too_large} = Limits.message(String.duplicate("x", 131_073))
    assert :ok = Limits.message(String.duplicate("é", 65_536))
    assert {:error, :frame_too_large} = Limits.message(String.duplicate("é", 65_537))
  end

  test "channel and model buckets enforce their named burst limits" do
    limiter = start_supervised!({Limits, name: nil, clock: fn -> 0 end})

    for {action, capacity} <- [frame: 120, model: 60, event: 30, artifact: 6] do
      for _ <- 1..capacity, do: assert(:ok = Limits.check("session", action, limiter))
      assert {:error, :rate_limited} = Limits.check("session", action, limiter)
    end
  end

  test "artifact, checkpoint, fit claims and their refusals share one per-minute budget" do
    limiter = start_supervised!({Limits, name: nil, clock: fn -> 0 end})
    for _ <- 1..2, do: assert(:ok = Limits.event("session", 100, "artifact", limiter))
    for _ <- 1..2, do: assert(:ok = Limits.event("session", 100, "checkpoint", limiter))
    assert :ok = Limits.event("session", 100, "fit_claim", limiter)
    assert :ok = Limits.event("session", 100, "fit_claim_refused", limiter)
    assert {:error, :rate_limited} = Limits.event("session", 100, "fit_claim_refused", limiter)
    assert {:error, :rate_limited} = Limits.event("session", 100, "checkpoint", limiter)
    assert :ok = Limits.event("session", 100, "turn_completed", limiter)
  end

  test "event byte budgets refill without counting reconnects as new allowances" do
    clock = start_supervised!({Agent, fn -> 0 end})
    limiter = start_supervised!({Limits, name: nil, clock: fn -> Agent.get(clock, & &1) end})
    for _ <- 1..4, do: assert(:ok = Limits.event("session", 65_536, "chat", limiter))
    assert {:error, :rate_limited} = Limits.event("session", 1, "chat", limiter)
    Agent.update(clock, fn _ -> to_timeout(second: 1) end)
    for _ <- 1..4, do: assert(:ok = Limits.event("session", 65_536, "chat", limiter))
    assert {:error, :rate_limited} = Limits.event("session", 1, "chat", limiter)
    assert :ok = Limits.event("other-session", 65_536, "chat", limiter)
  end
end
