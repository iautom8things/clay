defmodule Clay.Test.Env do
  @moduledoc "Application config changed for one test."

  import ExUnit.Callbacks

  @doc "Sets the `:clay` config `key` to `value` until the test ends."
  def put_env(key, value) do
    previous = Application.fetch_env(:clay, key)
    Application.put_env(:clay, key, value)

    on_exit(fn ->
      case previous do
        {:ok, old} -> Application.put_env(:clay, key, old)
        :error -> Application.delete_env(:clay, key)
      end
    end)
  end
end
