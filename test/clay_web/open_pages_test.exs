defmodule ClayWeb.OpenPagesTest do
  # The application's ClayWeb.OpenPages, with a fresh tenant per test.
  use Clay.TestCase, async: true
  @moduletag area: :ui

  alias ClayWeb.OpenPages

  setup do
    %{tenant: Ecto.UUID.generate()}
  end

  # A page: a process that joins the tenant's count, over a socket of its own
  # and with an id of its own unless given them, and reports what it gets.
  defp open(tenant, opts \\ []) do
    test = self()
    id = Keyword.get_lazy(opts, :id, fn -> "phx-#{System.unique_integer([:positive])}" end)

    pid =
      spawn_link(fn ->
        send(test, {:joined, self(), OpenPages.join(tenant, opts[:transport] || self(), id)})

        receive do
          message -> send(test, {:page, self(), message})
        end
      end)

    assert_receive {:joined, ^pid, result}
    {pid, result}
  end

  defp close(pid) do
    ref = Process.monitor(pid)
    Process.unlink(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
  end

  test "an account keeps 4 pages open, and another account still opens its own", %{tenant: tenant} do
    for _ <- 1..4, do: assert({_pid, :ok} = open(tenant))

    assert {_pid, {:error, :full}} = open(tenant)
    assert OpenPages.count(tenant) == 4
    assert {_pid, :ok} = open(Ecto.UUID.generate())
  end

  test "a page that exits frees its place", %{tenant: tenant} do
    [first | _] = for _ <- 1..4, do: elem(open(tenant), 0)

    close(first)

    assert OpenPages.count(tenant) == 3
    assert {_pid, :ok} = open(tenant)
  end

  test "a page over the socket of one already counted replaces it and closes it",
       %{tenant: tenant} do
    [_, _, _, left] = for _ <- 1..4, do: elem(open(tenant), 0)

    # A tab's next page can join before the page it left has exited, and a
    # script can join many over one socket: either way, one stays.
    assert {next, :ok} = open(tenant, transport: left)
    assert_receive {:page, ^left, {OpenPages, :close}}
    assert OpenPages.count(tenant) == 4
    assert {_pid, {:error, :full}} = open(tenant)

    assert {_pid, :ok} = open(tenant, transport: left)
    assert_receive {:page, ^next, {OpenPages, :close}}
    assert OpenPages.count(tenant) == 4
  end

  test "a page that rejoins on a new socket replaces its own page on the old one",
       %{tenant: tenant} do
    {stale, :ok} = open(tenant, id: "phx-tab")
    for _ <- 1..3, do: open(tenant)

    # The tab's socket dropped without a close frame: its page on the old
    # socket still counts while the tab rejoins at the cap.
    assert {_pid, :ok} = open(tenant, id: "phx-tab")
    assert_receive {:page, ^stale, {OpenPages, :close}}
    refute_receive {:page, _pid, _message}
    assert OpenPages.count(tenant) == 4
    assert {_pid, {:error, :full}} = open(tenant)
  end

  test "a rejoin at the cap replaces only the oldest page that shares its id",
       %{tenant: tenant} do
    # A duplicated tab shares the original's id: below the cap, both count.
    {original, :ok} = open(tenant, id: "phx-tab")
    {_duplicate, :ok} = open(tenant, id: "phx-tab")
    for _ <- 1..2, do: open(tenant)

    assert {_pid, :ok} = open(tenant, id: "phx-tab")
    assert_receive {:page, ^original, {OpenPages, :close}}
    refute_receive {:page, _pid, _message}
    assert OpenPages.count(tenant) == 4
  end

  test "make_room closes the oldest page, and only at the cap", %{tenant: tenant} do
    [oldest, second, third] = for _ <- 1..3, do: elem(open(tenant), 0)

    assert :ok = OpenPages.make_room(tenant)
    refute_receive {:page, _pid, _message}
    assert OpenPages.count(tenant) == 3

    {fourth, :ok} = open(tenant)
    assert :ok = OpenPages.make_room(tenant)

    assert_receive {:page, ^oldest, {OpenPages, :close}}
    refute_receive {:page, _pid, _message}
    assert Enum.all?([second, third, fourth], &Process.alive?/1)
    assert OpenPages.count(tenant) == 3
    assert {_pid, :ok} = open(tenant)
  end

  test "return_path keeps the pages it counts and sends anything else to the projects page" do
    for path <- [
          "/",
          "/usage",
          "/fit",
          "/comparisons",
          "/p/0b5c1c88-30d8-4c58-a0b2-3f1d1b3e4a6f",
          "/p/box_2"
        ],
        do: assert(OpenPages.return_path(path) == path)

    for path <- [
          nil,
          "",
          "https://evil.example/p/x",
          "//evil.example",
          "/p/",
          "/p/x/../y",
          "/p/x?y",
          "/users/log-in"
        ],
        do: assert(OpenPages.return_path(path) == "/")
  end
end
