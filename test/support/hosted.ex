defmodule Clay.Test.Hosted do
  @moduledoc """
  Setup that tests of hosted pages share: application config changed for one
  test, and a tenant with credits for hosted turns.
  """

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

  @doc """
  A project's files with every one the pages read at the cap the mirror
  keeps it to: 252 revisions (256 folders less the root, .clay, history and
  out) of 4 KiB meta.json, a 1 MiB manifest of one row of `{"":0}` and a
  1 MiB scene of one define of `""`.
  """
  def at_caps(project) do
    metas =
      for n <- 1..252, into: %{} do
        meta = %{
          "n" => n,
          "files" => [],
          "label" => "",
          "at" => "2026-10-10T00:00:00Z",
          "source" => "agent"
        }

        {".clay/history/#{String.pad_leading("#{n}", 4, "0")}/meta.json",
         fill(meta, ["files"], "", 4096)}
      end

    source = %{"type" => "scad", "file" => project.main, "defines" => %{"x" => []}}

    scene = %{
      "version" => 1,
      "objects" => [%{"id" => "box", "name" => "Box", "role" => "part", "source" => source}]
    }

    # The mirror gives each row a url, nil here. The row already has it, so
    # the manifest stays within the mirror's 1 MiB and is kept.
    manifest = %{"version" => 1, "objects" => [], "negatives" => [%{"x" => [], "url" => nil}]}

    Map.merge(metas, %{
      project.main => "cube(1);\n",
      ".clay/scene.json" =>
        fill(scene, ["objects", Access.at(0), "source", "defines", "x"], "", 1_048_576),
      ".clay/out/scene.json" =>
        fill(manifest, ["negatives", Access.at(0), "x"], %{"" => 0}, 1_048_576)
    })
  end

  # `map` encoded, with the list at `path` holding as many `item`s as fit in `size` bytes.
  defp fill(map, path, item, size) do
    room = size - byte_size(Jason.encode!(map))
    count = div(room + 1, byte_size(Jason.encode!(item)) + 1)
    map |> put_in(path, List.duplicate(item, count)) |> Jason.encode!()
  end

  @doc "Puts the tenant of `scope` on Pro for a month, with 750 allowance credits."
  def allowance(scope) do
    now = DateTime.utc_now()

    {:ok, account} =
      Clay.Usage.configure_account(
        scope.tenant_id,
        :pro,
        DateTime.add(now, -60),
        DateTime.shift(now, month: 1)
      )

    {:ok, _} =
      Clay.Usage.grant(
        scope.tenant_id,
        :allowance,
        750,
        "hosted",
        account.period_start,
        account.period_end
      )

    :ok
  end
end
