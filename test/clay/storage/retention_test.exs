defmodule Clay.Storage.RetentionTest do
  use Clay.TestCase, async: true
  @moduletag area: :storage
  alias Clay.Storage.{Checkpoint, Retention}

  @now ~U[2026-10-06 12:00:00Z]

  test "keeps the last 20 even when all checkpoints are older than the daily window" do
    checkpoints = for version <- 1..25, do: checkpoint(version, ~U[2026-08-01 00:00:00Z])
    assert Enum.map(Retention.expired(checkpoints, @now), & &1.version) == [5, 4, 3, 2, 1]
  end

  test "keeps the newest daily version across exactly 30 UTC dates plus the latest 20" do
    daily =
      for day <- 0..30, n <- 1..2 do
        checkpoint(day * 2 + n, DateTime.add(@now, (day - 30) * 86_400, :second))
      end

    latest = for version <- 63..87, do: checkpoint(version, @now)
    checkpoints = daily ++ latest
    expired = Retention.expired(Enum.reverse(checkpoints), @now)
    kept = checkpoints -- expired

    assert length(kept) == 49
    assert Enum.all?(68..87, fn version -> Enum.any?(kept, &(&1.version == version)) end)
    assert Enum.all?(2..29, fn day -> Enum.any?(kept, &(&1.version == day * 2 + 2)) end)
    assert Enum.any?(kept, &(&1.version == 4))
    refute Enum.any?(kept, &(&1.version in [1, 2, 3, 62, 63, 67]))
  end

  test "empty history and shared content use zero or one object charge" do
    assert Retention.expired([], @now) == []
    assert Retention.bytes([]) == 0
    first = checkpoint(1, @now)
    assert Retention.bytes([first, %{first | id: 2, version: 2}]) == first.size
  end

  defp checkpoint(version, time) do
    %Checkpoint{
      id: version,
      version: version,
      inserted_at: time,
      sha256: "sha-#{version}",
      size: 4
    }
  end
end
