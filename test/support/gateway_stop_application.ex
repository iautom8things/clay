defmodule Clay.GatewayStopApplication do
  @moduledoc false
  use Application

  @impl Application
  def start(_type, _args) do
    children =
      Enum.filter(Clay.Application.children(:gateway), fn child ->
        Supervisor.child_spec(child, []).id in [
          Clay.Gateway.Limits,
          Clay.Gateway.TPMBudget,
          Clay.Gateway.StreamSupervisor,
          Clay.Gateway.Streams,
          Clay.Gateway.Drain,
          ClayGateway.Endpoint
        ]
      end)

    Supervisor.start_link(children, strategy: :one_for_one)
  end

  @impl Application
  def prep_stop(state), do: Clay.Application.prep_stop(state)
end
