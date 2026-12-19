defmodule Clay.TrustedProxyRuntimeTest do
  # shared: runtime configuration reads and changes the process environment
  use Clay.TestCase, async: false
  @moduletag area: :runner

  @runtime Path.expand("../../config/runtime.exs", __DIR__)
  @env ~w(CLAY_HOSTED CLAY_ROLE CLAY_TRUSTED_PROXY_IPS)

  setup do
    previous = Map.new(@env, &{&1, System.get_env(&1)})
    Enum.each(@env, &System.delete_env/1)

    on_exit(fn ->
      for {name, value} <- previous,
          do: if(value, do: System.put_env(name, value), else: System.delete_env(name))
    end)
  end

  test "a hosted control node trusts only the loopback tunnel by default" do
    System.put_env("CLAY_HOSTED", "true")
    assert trusted() == [{127, 0, 0, 1}, {0, 0, 0, 0, 0, 0, 0, 1}]
  end

  test "an empty override trusts nobody, and local mode trusts nobody by default" do
    System.put_env("CLAY_HOSTED", "true")
    System.put_env("CLAY_TRUSTED_PROXY_IPS", "")
    assert trusted() == []

    System.delete_env("CLAY_HOSTED")
    System.delete_env("CLAY_TRUSTED_PROXY_IPS")
    assert trusted() == []
  end

  test "an explicit list replaces the hosted default" do
    System.put_env("CLAY_HOSTED", "true")
    System.put_env("CLAY_TRUSTED_PROXY_IPS", " 10.0.0.7 ")
    assert trusted() == [{10, 0, 0, 7}]
  end

  defp trusted do
    @runtime
    |> Config.Reader.read!(env: :test, target: :host)
    |> get_in([:clay, :trusted_proxy_ips])
  end
end
