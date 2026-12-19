defmodule Clay.RateLimiterTest do
  use Clay.TestCase, async: true
  @moduletag area: :runner
  alias Clay.RateLimiter

  setup do
    clock = start_supervised!({Agent, fn -> 0 end})
    limiter = start_supervised!({RateLimiter, name: nil, clock: fn -> Agent.get(clock, & &1) end})
    %{limiter: limiter, clock: clock}
  end

  test "a concurrent burst admits exactly the account capacity", %{limiter: limiter} do
    results =
      1..100
      |> Task.async_stream(
        fn _ -> RateLimiter.check(:turns, "account", {1, 2, 3, 4}, limiter) end,
        max_concurrency: 100,
        timeout: :infinity
      )
      |> Enum.map(fn {:ok, result} -> result end)

    assert Enum.count(results, &(&1 == :ok)) == 6
    assert Enum.count(results, &(&1 == {:error, {:rate_limited, 10}})) == 94
  end

  test "both dimensions are enforced across accounts, IPs and actions", %{limiter: limiter} do
    for n <- 1..20, do: assert(:ok = RateLimiter.check(:auth, "account-#{n}", :same_ip, limiter))

    assert {:error, {:rate_limited, 3}} =
             RateLimiter.check(:auth, "new-account", :same_ip, limiter)

    assert :ok = RateLimiter.check(:uploads, "new-account", :same_ip, limiter)

    for n <- 1..5,
        do: assert(:ok = RateLimiter.check(:auth, "one-account", {:different_ip, n}, limiter))

    assert {:error, {:rate_limited, 12}} =
             RateLimiter.check(:auth, "one-account", :new_ip, limiter)

    assert :ok = RateLimiter.check(:auth, "other-account", :new_ip, limiter)
  end

  test "tokens refill gradually and rejected calls do not debit either bucket", %{
    limiter: limiter,
    clock: clock
  } do
    for _ <- 1..3, do: assert(:ok = RateLimiter.check(:checkout, :account, :ip, limiter))

    assert {:error, {:rate_limited, 100}} =
             RateLimiter.check(:checkout, :account, :other, limiter)

    Agent.update(clock, fn _ -> to_timeout(second: 99) end)
    assert {:error, {:rate_limited, 1}} = RateLimiter.check(:checkout, :account, :other, limiter)
    Agent.update(clock, fn _ -> to_timeout(second: 100) end)
    assert :ok = RateLimiter.check(:checkout, :account, :other, limiter)

    assert {:error, {:rate_limited, 100}} =
             RateLimiter.check(:checkout, :account, :other, limiter)
  end

  test "idle keys expire and a full action fails closed without blocking other actions", %{
    clock: clock
  } do
    limiter =
      start_supervised!(
        {RateLimiter, name: nil, max_buckets: 1, clock: fn -> Agent.get(clock, & &1) end},
        id: :bounded
      )

    assert :ok = RateLimiter.check(:auth, nil, :ip, limiter)
    assert {:error, {:rate_limited, 60}} = RateLimiter.check(:auth, nil, :other, limiter)
    assert :ok = RateLimiter.check(:turns, nil, :other, limiter)
    assert :ok = RateLimiter.check_account(:email_links, :email, limiter)
    Agent.update(clock, fn _ -> to_timeout(minute: 10) end)
    send(limiter, :sweep)
    _ = :sys.get_state(limiter)
    assert :ok = RateLimiter.check(:auth, nil, :other, limiter)
  end

  test "an IPv6 /64 shares one bucket and IPv4 addresses stay separate", %{limiter: limiter} do
    for n <- 1..20,
        do: assert(:ok = RateLimiter.check_ip(:auth, {0x2001, 0xDB8, 1, 2, n, n, n, n}, limiter))

    assert {:error, {:rate_limited, _}} =
             RateLimiter.check_ip(:auth, {0x2001, 0xDB8, 1, 2, 0xFFFF, 0, 0, 1}, limiter)

    assert :ok = RateLimiter.check_ip(:auth, {0x2001, 0xDB8, 1, 3, 0, 0, 0, 1}, limiter)

    for _ <- 1..20, do: assert(:ok = RateLimiter.check_ip(:auth, {192, 0, 2, 1}, limiter))
    assert {:error, {:rate_limited, _}} = RateLimiter.check_ip(:auth, {192, 0, 2, 1}, limiter)
    assert :ok = RateLimiter.check_ip(:auth, {192, 0, 2, 2}, limiter)
  end

  test "staged auth checks charge IP once and keep email issuance separate", %{limiter: limiter} do
    for n <- 1..20 do
      assert :ok = RateLimiter.check_ip(:auth, :ip, limiter)
      assert :ok = RateLimiter.check_account(:auth, {:account, n}, limiter)
    end

    assert {:error, {:rate_limited, 3}} = RateLimiter.check_ip(:auth, :ip, limiter)

    for _ <- 1..5,
        do: assert(:ok = RateLimiter.check_account(:email_links, :email, limiter))

    assert {:error, {:rate_limited, 12}} =
             RateLimiter.check_account(:email_links, :email, limiter)

    assert :ok = RateLimiter.check_account(:auth, :email, limiter)
  end

  test "one user gets 10 sign-in emails an hour and 20 a day once the burst is spent", %{
    limiter: limiter,
    clock: clock
  } do
    sent = fn minutes ->
      for minute <- minutes, _ <- 1..5, reduce: 0 do
        sent ->
          Agent.update(clock, fn _ -> to_timeout(minute: minute) end)

          case RateLimiter.check_account(:login_emails, :user, limiter) do
            :ok -> sent + 1
            {:error, {:rate_limited, _}} -> sent
          end
      end
    end

    # A full hourly burst of 10, then one more every six minutes.
    assert sent.(0..59) == 19
    # The daily bucket then refills one every 72 minutes.
    assert sent.(60..(24 * 60 - 1)) == 20
    assert sent.((24 * 60)..(48 * 60 - 1)) == 20
    assert {:error, {:rate_limited, 360}} = rate_limited_after_burst(limiter, :fresh)
    assert :ok = RateLimiter.check_account(:login_emails, :other, limiter)
  end

  test "long-window buckets survive idle sweeps until they refill", %{
    limiter: limiter,
    clock: clock
  } do
    assert :ok = RateLimiter.check_account(:login_emails, :user, limiter)
    Agent.update(clock, fn _ -> to_timeout(minute: 30) end)
    send(limiter, :sweep)

    windows =
      :sys.get_state(limiter).buckets.login_emails |> Map.keys() |> Enum.map(&elem(&1, 1))

    assert windows == [{20, to_timeout(day: 1)}]

    Agent.update(clock, fn _ -> to_timeout(day: 1) end)
    send(limiter, :sweep)
    assert :sys.get_state(limiter).buckets == %{}
  end

  defp rate_limited_after_burst(limiter, user) do
    for _ <- 1..10, do: :ok = RateLimiter.check_account(:login_emails, user, limiter)
    RateLimiter.check_account(:login_emails, user, limiter)
  end

  test "an unavailable limiter fails closed" do
    assert {:error, {:rate_limited, 60}} = RateLimiter.check(:auth, nil, :ip, :missing_limiter)
  end
end
