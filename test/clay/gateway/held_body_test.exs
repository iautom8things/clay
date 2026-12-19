defmodule Clay.Gateway.HeldBodyTest do
  use Clay.TestCase, async: true
  @moduletag area: :runner

  alias Clay.Gateway.HeldBody

  @body %{"model" => "gpt-6.1-sol", "input" => [%{"role" => "user", "content" => "Tray"}]}

  # mix test compiles the test files while the first tests run. A module's first
  # call loads it through the code server, behind that compile, which can take
  # seconds in a full suite. Load what a holder runs before the timed waits, so
  # they measure the holder and not the code server.
  setup_all do
    Code.ensure_all_loaded!([HeldBody, Clay.Outbound])
  end

  test "upstream pulls the body with the provider's fields; the holder exits after it and screening" do
    holder = HeldBody.start(@body)
    HeldBody.watch(holder, self())
    monitor = Process.monitor(holder)
    test = self()

    screening =
      spawn(fn ->
        send(test, {:taken, HeldBody.take(holder)})

        receive do
          :done -> :ok
        end
      end)

    assert_receive {:taken, {:ok, @body}}, to_timeout(second: 2)
    assert {:error, :body_unavailable} = HeldBody.take(holder)

    upstream =
      Task.async(fn ->
        {:ok, length} = HeldBody.open(holder, %{"store" => false})
        {length, pull(holder, [])}
      end)

    {length, json} = Task.await(upstream)
    assert json == Jason.encode!(Map.merge(@body, %{"store" => false}))
    assert byte_size(json) == length

    refute_receive {:DOWN, ^monitor, _, _, _}, 100
    send(screening, :done)
    assert_receive {:DOWN, ^monitor, :process, ^holder, :normal}, to_timeout(second: 2)
  end

  test "a holder exits with the process that started it until an owner is named, then with the owner" do
    test = self()

    starter =
      spawn(fn ->
        send(test, {:holder, HeldBody.start(@body)})

        receive do
          :exit -> :ok
        end
      end)

    assert_receive {:holder, unwatched}, to_timeout(second: 2)
    monitor = Process.monitor(unwatched)
    send(starter, :exit)
    assert_receive {:DOWN, ^monitor, :process, ^unwatched, :normal}, to_timeout(second: 2)

    owner =
      spawn(fn ->
        receive do
          :exit -> :ok
        end
      end)

    holder = HeldBody.start(@body)
    HeldBody.watch(holder, owner)
    monitor = Process.monitor(holder)
    refute_receive {:DOWN, ^monitor, _, _, _}, 100
    send(owner, :exit)
    assert_receive {:DOWN, ^monitor, :process, ^holder, :normal}, to_timeout(second: 2)
  end

  test "an upstream that exits before pulling the last piece still lets the holder go" do
    holder = HeldBody.start(@body)
    HeldBody.watch(holder, self())
    monitor = Process.monitor(holder)
    test = self()

    screening =
      spawn(fn ->
        send(test, {:taken, HeldBody.take(holder)})

        receive do
          :done -> :ok
        end
      end)

    assert_receive {:taken, {:ok, @body}}, to_timeout(second: 2)
    send(screening, :done)

    upstream =
      Task.async(fn ->
        {:ok, _length} = HeldBody.open(holder, %{"store" => false})
        HeldBody.next(holder)
      end)

    assert {:ok, _piece} = Task.await(upstream)
    assert_receive {:DOWN, ^monitor, :process, ^holder, :normal}, to_timeout(second: 2)
  end

  defp pull(holder, pieces) do
    case HeldBody.next(holder) do
      {:ok, piece} -> pull(holder, [piece | pieces])
      :eof -> pieces |> Enum.reverse() |> IO.iodata_to_binary()
    end
  end
end
