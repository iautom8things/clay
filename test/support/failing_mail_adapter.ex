defmodule Clay.FailingMailAdapter do
  use Swoosh.Adapter

  @impl Swoosh.Adapter
  def deliver(_email, _config), do: {:error, :unavailable}
end
