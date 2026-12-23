defmodule Clay.Local do
  @moduledoc """
  Clay Local: the packaged release run by one person on their own machine.
  It serves plain HTTP on a loopback port,
  signs every browser in as the local owner and pays for model use with the
  owner's ChatGPT plan.
  """

  def enabled?, do: Application.get_env(:clay, :local, false) == true

  @doc """
  Whether Clay runs on its owner's Mac, not in Clay Local's Linux container, so
  Bambu Studio's app and Apple's reconstruction are there.
  """
  def mac?, do: not enabled?()

  @doc "`:ok` on the owner's Mac, or why the step can't run."
  def mac_only, do: if(mac?(), do: :ok, else: {:error, "needs Clay running on a Mac"})

  @doc "`Plug.SSL` exclusion: Clay Local serves plain HTTP to its own machine."
  def plain_http?(_conn), do: enabled?()
end
