defmodule Clay.SessionsRuntimeTest do
  # shared: runtime configuration reads and changes the process environment
  use Clay.TestCase, async: false
  @moduletag area: :runner

  @runtime Path.expand("../../config/runtime.exs", __DIR__)

  setup do
    previous = System.get_env("CLAY_SESSION_SIGNING_KEY")
    System.delete_env("CLAY_SESSION_SIGNING_KEY")

    on_exit(fn ->
      if previous,
        do: System.put_env("CLAY_SESSION_SIGNING_KEY", previous),
        else: System.delete_env("CLAY_SESSION_SIGNING_KEY")
    end)

    :ok
  end

  test "runtime loads a dedicated key independently of Phoenix signing secrets" do
    key = :crypto.strong_rand_bytes(32)
    System.put_env("CLAY_SESSION_SIGNING_KEY", Base.encode64(key))
    clay = @runtime |> Config.Reader.read!(env: :test, target: :host) |> Keyword.fetch!(:clay)
    assert clay[:session_signing_key] == key
  end

  test "runtime without a key leaves sandbox capabilities unavailable" do
    clay = @runtime |> Config.Reader.read!(env: :test, target: :host) |> Keyword.fetch!(:clay)
    refute Keyword.has_key?(clay, :session_signing_key)
  end

  test "runtime rejects malformed or incorrectly sized keys without printing their values" do
    for encoded <- [
          "",
          "invalid-base64",
          Base.encode64(:crypto.strong_rand_bytes(16)),
          Base.encode64(:crypto.strong_rand_bytes(64))
        ] do
      System.put_env("CLAY_SESSION_SIGNING_KEY", encoded)

      assert_raise RuntimeError,
                   "CLAY_SESSION_SIGNING_KEY must be Base64-encoded 32 random bytes",
                   fn -> Config.Reader.read!(@runtime, env: :test, target: :host) end
    end
  end
end
