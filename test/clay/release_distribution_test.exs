defmodule Clay.ReleaseDistributionTest do
  use Clay.TestCase, async: true
  @moduletag area: :runner
  @moduletag :integration

  @template Path.expand("../../rel/env.sh.eex", __DIR__)
  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    File.mkdir_p!(Path.join(dir, "releases"))
    File.write!(Path.join(dir, "releases/COOKIE"), "throwaway_build_cookie")
    script = Path.join(dir, "env.sh")
    File.write!(script, EEx.eval_file(@template))
    %{root: dir, script: script}
  end

  test "worker and gateway disable distribution despite inherited settings", context do
    for role <- ["worker", "gateway"] do
      assert {"none|unset", 0} =
               policy(context, %{
                 "CLAY_ROLE" => role,
                 "RELEASE_DISTRIBUTION" => "name",
                 "RELEASE_COOKIE" => "runtime_canary"
               })
    end
  end

  test "control requires a runtime cookie and refuses the baked cookie", context do
    for cookie <- [nil, "", "throwaway_build_cookie", "invalid cookie"] do
      {message, status} = policy(context, %{"CLAY_ROLE" => "control", "RELEASE_COOKIE" => cookie})
      assert status == 1
      assert message =~ "Control"
      refute message =~ "throwaway_build_cookie"
    end
  end

  test "gateway removes inherited control secrets before BEAM starts and retains its own secrets",
       context do
    excluded =
      ~w(DATABASE_URL SECRET_KEY_BASE CLAY_MAIL_FROM AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN CLAY_UPLOAD_BUCKET STRIPE_SECRET_KEY STRIPE_WEBHOOK_SECRET TURNSTILE_SECRET_KEY CLAY_SCREENING_OPERATOR_TOKEN CLAY_MCP_TOKEN OPENAI_API_KEY OPENAI_MODERATION_API_KEY OPENROUTER_API_KEY)

    retained =
      ~w(GATEWAY_DATABASE_URL GATEWAY_SECRET_KEY_BASE GATEWAY_TLS_KEY_FILE GATEWAY_OPENAI_API_KEY GATEWAY_FALLBACK_API_KEY GATEWAY_OPENROUTER_API_KEY CLAY_SESSION_SIGNING_KEY)

    variables = excluded ++ retained
    env = Map.new(variables, &{&1, "fixture-canary"}) |> Map.put("CLAY_ROLE", "gateway")

    report =
      Enum.map_join(variables, "; ", fn variable -> "printf '%s' \"${#{variable}+present}\"" end)

    assert {output, 0} = policy(context, env, report)
    assert output == String.duplicate("present", length(retained))
  end

  test "default control keeps the runtime cookie and binds epmd to loopback", context do
    assert {"sname|runtime_canary|127.0.0.1|clay@localhost", 0} =
             policy(
               context,
               %{"CLAY_ROLE" => nil, "RELEASE_COOKIE" => "runtime_canary"},
               ~s(printf '%s|%s|%s|%s' "$RELEASE_DISTRIBUTION" "$RELEASE_COOKIE" "$ERL_EPMD_ADDRESS" "$RELEASE_NODE")
             )
  end

  test "unknown roles fail before the release starts", context do
    assert {"CLAY_ROLE must be control, gateway, or worker\n", 1} =
             policy(context, %{"CLAY_ROLE" => "unexpected"})
  end

  test "release assemblies replace the baked cookie with a fresh throwaway", context do
    path = Path.join(context.root, "releases/COOKIE")

    Enum.reduce(1..2, File.read!(path), fn _, previous ->
      options = Clay.MixProject.project()[:releases][:clay]
      assert :ok = Mix.Release.make_cookie(%Mix.Release{options: options}, path)
      cookie = File.read!(path)
      assert byte_size(Base.decode32!(cookie)) == 40
      assert cookie == options[:cookie]
      refute cookie == previous
      cookie
    end)
  end

  defp policy(
         context,
         env,
         report \\ ~s(printf '%s|%s' "$RELEASE_DISTRIBUTION" "${RELEASE_COOKIE-unset}")
       ) do
    System.cmd("sh", ["-c", ~s(. "$1"; #{report}), "sh", context.script],
      env: Map.to_list(Map.put(env, "RELEASE_ROOT", context.root)),
      stderr_to_stdout: true
    )
  end
end
