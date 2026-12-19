defmodule Clay.Hosted do
  @moduledoc "Runtime policy for features excluded from hosted Clay."

  def enabled?, do: Application.get_env(:clay, :hosted, false) == true

  @doc """
  Whether Clay runs in single-owner local mode (both the Mac Clay Local dev
  service and the packaged local release). False whenever hosted multi-tenant
  mode is enabled.
  """
  def owner_mode?, do: not enabled?()

  def role, do: Application.get_env(:clay, :role, :control)

  def message, do: "not available in hosted Clay"

  def local_only do
    if enabled?(), do: {:error, message()}, else: :ok
  end

  @doc """
  Whether Clay runs on its owner's Mac: neither hosted nor Clay Local's Linux
  container, so Bambu Studio's app and Apple's reconstruction are there.
  """
  def mac?, do: not enabled?() and not Clay.Local.enabled?()

  def mac_only do
    cond do
      enabled?() -> {:error, message()}
      Clay.Local.enabled?() -> {:error, "needs Clay running on a Mac"}
      true -> :ok
    end
  end

  def uv_flags, do: if(enabled?(), do: ["--no-sync"], else: [])

  def env, do: [{"CLAY_HOSTED", to_string(enabled?())}, {"CLAY_ROLE", to_string(role())}]
end
