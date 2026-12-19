defmodule Clay.Test.HeldStorage do
  @moduledoc """
  A project storage stand-in whose GET never answers: it sends `test`
  `{:held, pid}` and waits until that process is killed. Only `get/2` is
  served, which is all a mirror run calls once its checkpoint is promoted.
  """

  def get(%{test: test}, _key) do
    send(test, {:held, self()})

    receive do
      :never -> {:error, :never}
    end
  end
end
