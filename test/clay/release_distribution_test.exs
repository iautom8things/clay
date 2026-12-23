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

  test "a release requires a runtime cookie and refuses the baked cookie", context do
    for cookie <- [nil, "", "throwaway_build_cookie", "invalid cookie"] do
      {message, status} = policy(context, %{"RELEASE_COOKIE" => cookie})
      assert status == 1
      assert message =~ ~r/cookie/i
      refute message =~ "throwaway_build_cookie"
    end
  end

  test "a release keeps the runtime cookie and binds epmd to loopback", context do
    assert {"sname|runtime_canary|127.0.0.1|clay@localhost", 0} =
             policy(
               context,
               %{"RELEASE_COOKIE" => "runtime_canary"},
               ~s(printf '%s|%s|%s|%s' "$RELEASE_DISTRIBUTION" "$RELEASE_COOKIE" "$ERL_EPMD_ADDRESS" "$RELEASE_NODE")
             )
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
