defmodule Clay.Sandbox.ECSRoleTest do
  # ECS signing reads the default-named Clay.AWS.InstanceRole and AssumedRole.
  # shared: application config sandbox, session_signing_key is global
  use Clay.DataCase, async: false
  @moduletag area: :runner

  import ExUnit.CaptureLog
  alias Clay.AWS.{AssumedRole, InstanceRole}
  alias Clay.{FakeIMDS, FakeSTS}
  alias Clay.Sandbox.{Attempt, Launcher}

  @arn "arn:aws:iam::333333333333:role/clay-production-launch"

  setup do
    {state, config} = Clay.SandboxAPI.start(:ecs)

    config =
      Map.put(config, :signing,
        service: :ecs,
        region: "us-east-1",
        credentials: {:assume_role, @arn}
      )

    original = Application.get_env(:clay, :sandbox)
    key = Application.get_env(:clay, :session_signing_key)
    Application.put_env(:clay, :sandbox, config)
    Application.put_env(:clay, :session_signing_key, :crypto.strong_rand_bytes(32))

    on_exit(fn ->
      if original,
        do: Application.put_env(:clay, :sandbox, original),
        else: Application.delete_env(:clay, :sandbox)

      if key,
        do: Application.put_env(:clay, :session_signing_key, key),
        else: Application.delete_env(:clay, :session_signing_key)
    end)

    instance = FakeIMDS.keys("INSTANCEKEY", "instance-secret", "instance-token", 3600)
    {_imds, imds_url} = FakeIMDS.start!(instance)
    start_supervised!({InstanceRole, endpoint: imds_url})

    {sts, sts_url} = FakeSTS.start!(instance, launch_keys())
    # No wait after a failed AssumeRole, so the test can bring STS straight back.
    assumed = [region: "us-east-1", endpoint: sts_url, retry: 0]
    start_supervised!({AssumedRole, assumed})

    {scope, project} = Clay.SandboxAPI.paid_project()
    %{state: state, sts: sts, assumed: assumed, scope: scope, project: project}
  end

  defp launch_keys, do: FakeSTS.keys("LAUNCHKEY", "launch-secret", "launch-token", 3600)

  defp calls(state, action \\ nil) do
    state
    |> Agent.get(& &1.calls)
    |> Enum.count(fn {called, _} -> is_nil(action) or called == action end)
  end

  test "the launcher signs every ECS call with the launch role it assumes", ctx do
    {:ok, attempt} = Launcher.design(ctx.scope, ctx.project)
    assert {:ok, %{state: :running}} = Launcher.reconcile(attempt.id)
    Launcher.stop(attempt.id)
    assert {:ok, %{state: :stopped}} = Launcher.reconcile(attempt.id)

    signed = Agent.get(ctx.state, & &1.signed)

    assert MapSet.new(signed, &elem(&1, 0)) ==
             MapSet.new(~w(DescribeTaskDefinition RunTask ListTasks DescribeTasks StopTask))

    for {_action, authorization, token} <- signed do
      assert authorization =~
               ~r"\AAWS4-HMAC-SHA256 Credential=LAUNCHKEY/\d{8}/us-east-1/ecs/aws4_request,"

      assert token == "launch-token"
    end

    # One AssumeRole, signed with the instance role's keys, serves every call.
    assert_received {:sts, %{"RoleArn" => @arn}, "INSTANCEKEY", "instance-token"}
    refute_received {:sts, _, _, _}
  end

  test "without the launch role's keys ECS hears nothing, and the launch goes ahead once STS answers",
       ctx do
    FakeSTS.set(ctx.sts, :down)

    capture_log(fn ->
      assert {:error, :aws_credentials_unavailable} = Launcher.design(ctx.scope, ctx.project)
    end)

    assert Repo.aggregate(Attempt, :count) == 0
    assert calls(ctx.state) == 0

    FakeSTS.set(ctx.sts, launch_keys())
    {:ok, attempt} = Launcher.design(ctx.scope, ctx.project)

    # A restarted control has no keys cached, and STS is down again.
    stop_supervised!(AssumedRole)
    start_supervised!({AssumedRole, ctx.assumed})
    FakeSTS.set(ctx.sts, :down)
    before = calls(ctx.state)

    capture_log(fn ->
      assert {:error, :aws_credentials_unavailable} = Launcher.reconcile(attempt.id)
    end)

    assert calls(ctx.state) == before
    assert Repo.get!(Attempt, attempt.id).state == :admitted

    FakeSTS.set(ctx.sts, launch_keys())
    assert {:ok, %{state: :running}} = Launcher.reconcile(attempt.id)
    assert calls(ctx.state, "RunTask") == 1
  end
end
