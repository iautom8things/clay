defmodule Clay.Sandbox.RuntimeTest do
  # shared: the application sandbox runtime and launcher supervisors
  use Clay.TestCase, async: false
  @moduletag area: :runner
  @runtime Path.expand("../../../config/runtime.exs", __DIR__)

  setup do
    old = System.get_env("CLAY_SANDBOX_CONFIG_FILE")
    path = Path.join(System.tmp_dir!(), "clay-sandbox-#{Ecto.UUID.generate()}.json")
    System.put_env("CLAY_SANDBOX_CONFIG_FILE", path)

    on_exit(fn ->
      File.rm(path)

      if old,
        do: System.put_env("CLAY_SANDBOX_CONFIG_FILE", old),
        else: System.delete_env("CLAY_SANDBOX_CONFIG_FILE")
    end)

    %{path: path}
  end

  test "runtime selects reviewed local profiles without AWS credentials or calls", %{path: path} do
    digest = "sha256:" <> String.duplicate("b", 64)

    profile = %{
      "image" => "local@" <> digest,
      "image_digest" => digest,
      "command" => ["sleep", "3600"],
      "gateway_url" => "https://10.0.1.5:444",
      "gateway_ca_pem" => "-----BEGIN CERTIFICATE-----\nfixture\n-----END CERTIFICATE-----\n"
    }

    File.write!(
      path,
      Jason.encode!(%{
        "adapter" => "docker",
        "endpoint" => "http://127.0.0.1:2375",
        "profiles" => %{"design" => profile, "export" => profile}
      })
    )

    config =
      Config.Reader.read!(@runtime, env: :test, target: :host)
      |> Keyword.fetch!(:clay)
      |> Keyword.fetch!(:sandbox)

    assert config.adapter == :docker
    assert config.profiles.export.image == "local@" <> digest
    assert config.profiles.design.gateway_url == "https://10.0.1.5:444"
    assert config.profiles.design.gateway_ca_pem =~ "BEGIN CERTIFICATE"
    assert config.signing == nil
  end

  test "invalid runtime configuration refuses startup with a fixed error", %{path: path} do
    File.write!(path, ~s({"adapter":"unexpected-secret","profiles":{}}))

    assert_raise RuntimeError,
                 "Invalid sandbox configuration or missing launch credentials",
                 fn ->
                   Config.Reader.read!(@runtime, env: :test, target: :host)
                 end
  end
end
