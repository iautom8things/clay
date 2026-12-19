defmodule Clay.TLSFixtures do
  @moduledoc false

  import ExUnit.Callbacks, only: [start_supervised!: 1]

  @doc """
  Serves `ClayGateway.Endpoint` over TLS on 127.0.0.1 with a certificate for
  `host` that a fresh CA signed, all written to `dir`. Returns the port and
  the CA, certificate and key files.
  """
  def gateway_listener(dir, host \\ "localhost") do
    files = certificate(dir, host)

    listener =
      start_supervised!(
        {Bandit,
         plug: ClayGateway.Endpoint,
         scheme: :https,
         ip: {127, 0, 0, 1},
         port: 0,
         certfile: files.cert,
         keyfile: files.key,
         startup_log: false}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(listener)
    Map.put(files, :port, port)
  end

  # A fresh CA in `dir` and a server certificate it signed for `host` and 127.0.0.1.
  defp certificate(dir, host) do
    [ca, ca_key, cert, key, csr, ext] =
      Enum.map(
        ~w(ca.pem ca.key gateway.pem gateway.key gateway.csr gateway.ext),
        &Path.join(dir, &1)
      )

    File.write!(
      ext,
      "subjectAltName=DNS:#{host},IP:127.0.0.1\nbasicConstraints=CA:FALSE\nextendedKeyUsage=serverAuth\n"
    )

    for args <- [
          ~w(req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=gateway-ca
             -addext basicConstraints=critical,CA:TRUE -out) ++ [ca, "-keyout", ca_key],
          ~w(req -new -newkey rsa:2048 -nodes -subj) ++
            ["/CN=" <> host, "-out", csr, "-keyout", key],
          ~w(x509 -req -days 1 -CAcreateserial -in) ++
            [csr, "-CA", ca, "-CAkey", ca_key, "-extfile", ext, "-out", cert]
        ] do
      {_, 0} = System.cmd("openssl", args, stderr_to_stdout: true)
    end

    %{ca: ca, cert: cert, key: key}
  end
end
