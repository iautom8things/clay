defmodule Clay.AdmissionTest do
  # shared: application config Turnstile, hosted is global
  use Clay.DataCase, async: false
  @moduletag area: :runner
  alias Clay.{Admission, Accounts.Scope, Turnstile}
  import Clay.AccountsFixtures

  setup do
    previous_hosted = Application.fetch_env(:clay, :hosted)
    Application.put_env(:clay, :hosted, true)
    on_exit(fn -> Clay.FakeAgentCLI.restore_env([{:hosted, previous_hosted}]) end)
    Clay.TurnstileFixtures.setup_turnstile()
    %{scope: Scope.for_user(user_fixture()), ip: {192, 0, 2, 1}}
  end

  test "signup, trial and checkout accept the test token with test keys", %{scope: scope} do
    for action <- [:signup, :trial, :checkout] do
      ip = {192, 0, 2, rem(System.unique_integer([:positive]), 254) + 1}
      assert :ok = Admission.authorize(action, scope, ip, "XXXX.DUMMY.TOKEN.XXXX")
    end
  end

  test "trial and checkout require a signed-in account before verification" do
    Req.Test.stub(Turnstile, fn _ -> flunk("unauthenticated billing reached Cloudflare") end)

    for action <- [:trial, :checkout] do
      assert {:error, :unauthenticated} = Admission.authorize(action, nil, :ip, "token")
    end
  end

  test "trial and checkout share the account bucket, even across IPs", %{scope: scope} do
    for action <- [:trial, :checkout, :trial] do
      assert :ok = Admission.authorize(action, scope, {192, 0, 2, 2}, "XXXX.DUMMY.TOKEN.XXXX")
    end

    Req.Test.stub(Turnstile, fn _ -> flunk("throttled billing reached Cloudflare") end)

    assert {:error, {:rate_limited, _}} =
             Admission.authorize(:checkout, scope, {192, 0, 2, 3}, "token")
  end

  test "wrong action and hostname cannot authorize a different form", %{scope: scope} do
    config = Application.fetch_env!(:clay, Turnstile)

    Application.put_env(
      :clay,
      Turnstile,
      Keyword.merge(config,
        site_key: "real-site",
        secret_key: "real-secret",
        hostname: "clay.example"
      )
    )

    for {action, body} <- [
          {:signup, %{success: true, action: "checkout", hostname: "clay.example"}},
          {:trial, %{success: true, action: "trial", hostname: "evil.example"}},
          {:checkout, %{success: true, action: "signup", hostname: "clay.example"}}
        ] do
      Req.Test.stub(Turnstile, &Req.Test.json(&1, body))
      assert {:error, :challenge} = Admission.authorize(action, scope, {192, 0, 2, 4}, "token")
    end
  end

  test "long waits read in minutes or hours" do
    assert Admission.message({:rate_limited, 12}) == "Too many attempts. Wait 12s."
    assert Admission.message({:rate_limited, 4320}) == "Too many attempts. Wait 72 min."
    assert Admission.message({:rate_limited, 7201}) == "Too many attempts. Wait 3 h."
  end
end
