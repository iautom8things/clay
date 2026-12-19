defmodule Clay.Gates.TLS do
  @moduledoc false
  # A throwaway CA and localhost certificate, and the gateway's production
  # listener options, so tests can run the gateway and its fakes over TLS.

  @doc "A fresh CA and a localhost certificate it signed, as `:ssl` options."
  def credentials do
    options = [digest: :sha256, key: {:namedCurve, :secp256r1}]
    root = :public_key.pkix_test_root_cert(~c"Clay test CA", options)
    localhost = {:Extension, {2, 5, 29, 17}, false, [dNSName: ~c"localhost"]}
    :public_key.pkix_test_data(%{root: root, peer: [extensions: [localhost]] ++ options})
  end

  @doc "Writes the certificate, key and CA bundle of `credentials` as PEM files in `dir`."
  def write!(credentials, dir) do
    {key_type, key} = credentials[:key]

    files = %{
      cert: {Path.join(dir, "gateway.pem"), [{:Certificate, credentials[:cert], :not_encrypted}]},
      key: {Path.join(dir, "gateway.key"), [{key_type, key, :not_encrypted}]},
      ca:
        {Path.join(dir, "ca.pem"),
         for(der <- credentials[:cacerts], do: {:Certificate, der, :not_encrypted})}
    }

    Map.new(files, fn {name, {path, entries}} ->
      File.write!(path, :public_key.pem_encode(entries))
      {name, path}
    end)
  end

  @doc "Client options that trust `credentials` and verify localhost."
  def client(credentials) do
    [
      verify: :verify_peer,
      cacerts: credentials[:cacerts],
      server_name_indication: ~c"localhost",
      customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
    ]
  end

  @doc "The gateway's `https` listener options as config/runtime.exs builds them in production."
  def production_https(files \\ %{key: "/certs/gateway.key", cert: "/certs/gateway.pem"}) do
    env = %{
      "CLAY_ROLE" => "gateway",
      "GATEWAY_DATABASE_URL" => "ecto://clay_gateway@localhost/gateway",
      "GATEWAY_SECRET_KEY_BASE" => String.duplicate("test", 16),
      "GATEWAY_TLS_KEY_FILE" => files.key,
      "GATEWAY_TLS_CERT_FILE" => files.cert,
      "GATEWAY_ORG_TPM_LIMIT" => "1000000",
      "GATEWAY_TPM_BUDGET" => "500000"
    }

    previous = Map.new(env, fn {key, _} -> {key, System.get_env(key)} end)

    try do
      System.put_env(env)
      path = Path.expand("../../../config/runtime.exs", __DIR__)
      Config.Reader.read!(path, env: :prod, target: :host)[:clay][ClayGateway.Endpoint][:https]
    after
      for {key, value} <- previous do
        if value, do: System.put_env(key, value), else: System.delete_env(key)
      end
    end
  end
end
