defmodule ClayWeb.PageLoadsTest do
  # The application's ClayWeb.PageLoads, hosted, with a fresh tenant per test.
  # shared: application config hosted is global
  use Clay.TestCase, async: false
  @moduletag area: :ui

  import Clay.Test.Hosted, only: [put_env: 2]

  alias ClayWeb.PageLoads

  setup do
    put_env(:hosted, true)
    %{tenant: Ecto.UUID.generate()}
  end

  # A page load: a process that says when its load starts, or that it was
  # refused, and ends it when told to finish or raise, then lives on, as a
  # page or a kept-alive connection does. It returns once PageLoads has its
  # request, so loads line up in the order they were made.
  defp load(tenant) do
    test = self()
    server = Process.whereis(PageLoads)
    :erlang.trace(server, true, [:receive])

    pid =
      spawn_link(fn ->
        try do
          result =
            PageLoads.run(tenant, fn ->
              send(test, {:loading, self()})

              receive do
                :finish -> :ok
                :raise -> raise "the mount failed"
              end
            end)

          if result == {:error, :busy}, do: send(test, {:busy, self()})
        rescue
          RuntimeError -> :ok
        end

        receive do: (:exit -> :ok)
      end)

    assert_receive {:trace, ^server, :receive,
                    {:"$gen_call", {^pid, _tag}, {:start, ^tenant, :wait}}}

    :erlang.trace(server, false, [:receive])
    pid
  end

  defp kill(pid) do
    ref = Process.monitor(pid)
    Process.unlink(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
  end

  test "an account runs 2 loads at once, the next ones in turn, and another account's meanwhile",
       %{tenant: tenant} do
    [first, second, third, fourth] = for _ <- 1..4, do: load(tenant)
    assert_receive {:loading, ^first}
    assert_receive {:loading, ^second}

    other = load(Ecto.UUID.generate())
    assert_receive {:loading, ^other}
    refute_received {:loading, _waiting}

    send(second, :finish)
    assert_receive {:loading, ^third}
    refute_receive {:loading, ^fourth}

    send(first, :finish)
    assert_receive {:loading, ^fourth}
  end

  test "a load that raises or is killed frees its slot", %{tenant: tenant} do
    [first, second, third, fourth] = for _ <- 1..4, do: load(tenant)
    assert_receive {:loading, ^first}
    assert_receive {:loading, ^second}

    send(first, :raise)
    assert_receive {:loading, ^third}

    kill(second)
    assert_receive {:loading, ^fourth}
  end

  test "a waiter that exits leaves the line", %{tenant: tenant} do
    [first, _second, gone, next] = for _ <- 1..4, do: load(tenant)
    assert_receive {:loading, ^first}

    kill(gone)
    send(first, :finish)

    assert_receive {:loading, ^next}
    refute_received {:loading, ^gone}
  end

  test "a load past the account's line is refused at once, and another account's isn't",
       %{tenant: tenant} do
    [first, _second, third | _] =
      loads = for _ <- 1..(PageLoads.max() + PageLoads.max_waiting()), do: load(tenant)

    refused = load(tenant)
    assert_receive {:busy, ^refused}

    other = load(Ecto.UUID.generate())
    assert_receive {:loading, ^other}

    # A waiter takes the slot that frees, which makes room in the line.
    send(first, :finish)
    assert_receive {:loading, ^third}
    next = load(tenant)
    for pid <- tl(loads), do: send(pid, :finish)

    assert_receive {:loading, ^next}
    refute_received {:busy, ^next}
    refute_received {:loading, ^refused}
  end

  # A page stays open after its load: what the load decoded and dropped goes
  # with its slot, not 15 s later when the page hibernates.
  test "a load leaves its process collected", %{tenant: tenant} do
    page =
      Task.async(fn ->
        {:ok, decoded} = PageLoads.run(tenant, fn -> length(Enum.to_list(1..1_000_000)) end)
        {decoded, Process.info(self(), :memory)}
      end)

    assert {1_000_000, {:memory, bytes}} = Task.await(page)
    assert bytes < 1_000_000
  end

  test "run_now runs only with a slot free, and never takes a place in line", %{tenant: tenant} do
    assert {:ok, :ran} = PageLoads.run_now(tenant, fn -> :ran end)

    [first, second, waiter] = for _ <- 1..3, do: load(tenant)
    assert_receive {:loading, ^first}
    assert_receive {:loading, ^second}

    assert {:error, :busy} = PageLoads.run_now(tenant, fn -> flunk("ran without a slot") end)

    send(first, :finish)
    assert_receive {:loading, ^waiter}
  end

  test "Local Clay counts nothing", %{tenant: tenant} do
    put_env(:hosted, false)
    test = self()

    loads =
      for _ <- 1..3 do
        spawn_link(fn ->
          PageLoads.run(tenant, fn ->
            send(test, {:loading, self()})
            receive do: (:finish -> :ok)
          end)
        end)
      end

    for pid <- loads, do: assert_receive({:loading, ^pid})
  end
end
