defmodule Clay.AWS.AssumedRoleTest do
  use Clay.TestCase, async: true
  @moduletag area: :runner

  import ExUnit.CaptureLog
  alias Clay.AWS.{AssumedRole, InstanceRole}
  alias Clay.{FakeIMDS, FakeSTS}

  @arn "arn:aws:iam::333333333333:role/clay-production-launch"

  setup do
    instance = FakeIMDS.keys("INSTANCEKEY", "instance-secret", "instance-token", 3600)
    {_imds, imds_url} = FakeIMDS.start!(instance)
    name = unique(:instance_role)
    start_supervised!({InstanceRole, name: name, endpoint: imds_url, timeout: 5_000}, id: name)
    %{instance: instance, instance_role: name}
  end

  defp unique(prefix), do: :"#{prefix}_#{System.unique_integer([:positive])}"

  defp start(ctx, keys, opts \\ []) do
    {sts, url} = FakeSTS.start!(ctx.instance, keys)
    name = unique(:assumed_role)

    start_supervised!(
      {AssumedRole,
       [name: name, region: "us-east-1", endpoint: url, instance_role: ctx.instance_role] ++
         opts},
      id: name
    )

    {sts, name}
  end

  defp keys(id, seconds), do: FakeSTS.keys(id, "secret-#{id}", "token-#{id}", seconds)

  defp expected(id),
    do: %{access_key_id: id, secret_access_key: "secret-#{id}", session_token: "token-#{id}"}

  test "assumes the role with the instance role's keys and keeps the set until near expiry",
       ctx do
    {_sts, name} = start(ctx, keys("LAUNCHKEY1", 3600))

    assert AssumedRole.credentials(@arn, name) == {:ok, expected("LAUNCHKEY1")}

    assert_received {:sts,
                     %{
                       "RoleArn" => @arn,
                       "RoleSessionName" => "clay-control",
                       "DurationSeconds" => "3600"
                     }, "INSTANCEKEY", "instance-token"}

    assert AssumedRole.credentials(@arn, name) == {:ok, expected("LAUNCHKEY1")}
    refute_received {:sts, _, _, _}
  end

  test "keys with under 15 minutes left are assumed again on the next call", ctx do
    {sts, name} = start(ctx, keys("LAUNCHKEY1", 600), retry: 0)
    assert AssumedRole.credentials(@arn, name) == {:ok, expected("LAUNCHKEY1")}

    FakeSTS.set(sts, keys("LAUNCHKEY2", 3600))
    assert AssumedRole.credentials(@arn, name) == {:ok, expected("LAUNCHKEY2")}
    assert AssumedRole.credentials(@arn, name) == {:ok, expected("LAUNCHKEY2")}

    assert_received {:sts, _, _, _}
    assert_received {:sts, _, _, _}
    refute_received {:sts, _, _, _}
  end

  test "while STS fails, keys are used until five minutes before they expire", ctx do
    {sts, name} = start(ctx, keys("LAUNCHKEY1", 600), retry: 0)
    assert {:ok, %{access_key_id: "LAUNCHKEY1"}} = AssumedRole.credentials(@arn, name)

    FakeSTS.set(sts, :down)

    log =
      capture_log(fn ->
        assert {:ok, %{access_key_id: "LAUNCHKEY1"}} = AssumedRole.credentials(@arn, name)
      end)

    assert log =~ "aws_assume_role_failed"
    assert log =~ "status: 503,"

    # Four minutes left is too short, whether just assumed or kept from before.
    {sts, name} = start(ctx, keys("LAUNCHKEY3", 240), retry: 0)
    assert AssumedRole.credentials(@arn, name) == {:error, :aws_credentials_unavailable}
    FakeSTS.set(sts, :down)

    capture_log(fn ->
      assert AssumedRole.credentials(@arn, name) == {:error, :aws_credentials_unavailable}
    end)
  end

  # Say the host's clock runs fast: every set looks near expiry.
  test "keys that come back with under 15 minutes left leave STS alone for 30 seconds", ctx do
    {_sts, name} = start(ctx, keys("LAUNCHKEY1", 600))

    for _ <- 1..3 do
      assert AssumedRole.credentials(@arn, name) == {:ok, expected("LAUNCHKEY1")}
    end

    assert_received {:sts, _, _, _}
    refute_received {:sts, _, _, _}
  end

  test "after a failed AssumeRole, STS is left alone for 30 seconds", ctx do
    {_sts, name} = start(ctx, :down)

    log =
      capture_log(fn ->
        for _ <- 1..3 do
          assert AssumedRole.credentials(@arn, name) == {:error, :aws_credentials_unavailable}
        end
      end)

    assert_received {:sts, _, _, _}
    refute_received {:sts, _, _, _}
    assert length(Regex.scan(~r/aws_assume_role_failed/, log)) == 1

    # Once the interval is over, the next call asks again.
    {sts, name} = start(ctx, :down, retry: 0)

    capture_log(fn ->
      assert AssumedRole.credentials(@arn, name) == {:error, :aws_credentials_unavailable}
    end)

    FakeSTS.set(sts, keys("LAUNCHKEY2", 3600))
    assert AssumedRole.credentials(@arn, name) == {:ok, expected("LAUNCHKEY2")}
  end

  test "a refused AssumeRole is logged with its status and hands out nothing", ctx do
    {_sts, name} = start(ctx, :denied)

    log =
      capture_log(fn ->
        assert AssumedRole.credentials(@arn, name) == {:error, :aws_credentials_unavailable}
      end)

    assert log =~ "aws_assume_role_failed"
    assert log =~ "status: 403,"
  end

  test "an answer with a DTD or without every key is refused", ctx do
    {sts, name} = start(ctx, keys("LAUNCHKEY1", 3600), retry: 0)
    expiration = DateTime.utc_now(:second) |> DateTime.add(3600) |> DateTime.to_iso8601()

    for body <- [
          ~s(<!DOCTYPE x [<!ENTITY k "LAUNCHKEY1">]><AssumeRoleResponse/>),
          "<AssumeRoleResponse><AssumeRoleResult><Credentials>" <>
            "<AccessKeyId>LAUNCHKEY1</AccessKeyId><Expiration>#{expiration}</Expiration>" <>
            "</Credentials></AssumeRoleResult></AssumeRoleResponse>",
          "not xml",
          <<0xFF>>
        ] do
      FakeSTS.set(sts, {:body, body})

      log =
        capture_log(fn ->
          assert AssumedRole.credentials(@arn, name) == {:error, :aws_credentials_unavailable}
        end)

      assert log =~ "aws_assume_role_failed"
      assert log =~ "status: 200,"
      assert_received {:sts, _, _, _}
    end
  end

  test "without the instance role's keys STS is never asked", ctx do
    {_imds, url} = FakeIMDS.start!(:down)
    instance_role = unique(:instance_role)

    capture_log(fn ->
      start_supervised!({InstanceRole, name: instance_role, endpoint: url, timeout: 5_000},
        id: instance_role
      )
    end)

    {_sts, name} = start(%{ctx | instance_role: instance_role}, keys("LAUNCHKEY1", 3600))

    log =
      capture_log(fn ->
        assert AssumedRole.credentials(@arn, name) == {:error, :aws_credentials_unavailable}
      end)

    assert log =~ "aws_assume_role_failed"
    refute_received {:sts, _, _, _}
  end

  test "not started, it has no keys" do
    assert AssumedRole.credentials(@arn, unique(:missing)) ==
             {:error, :aws_credentials_unavailable}
  end
end
