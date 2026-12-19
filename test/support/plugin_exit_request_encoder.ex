defimpl Jason.Encoder, for: Clay.PluginExitRequest do
  import ExUnit.Assertions

  @impl Jason.Encoder
  def encode(_value, opts) do
    assert_receive {port, {:exit_status, _status}} = exit, to_timeout(second: 5)
    assert is_port(port)
    assert Port.info(port) == nil
    send(self(), exit)

    Jason.Encode.map(%{}, opts)
  end
end
