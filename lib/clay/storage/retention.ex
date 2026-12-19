defmodule Clay.Storage.Retention do
  @moduledoc "Keeps the latest 20 versions and the newest version on each of 30 UTC dates."

  def expired(checkpoints, now) do
    ordered = Enum.sort_by(checkpoints, & &1.version, :desc)
    today = DateTime.to_date(now)
    first_day = Date.add(today, -29)

    daily =
      ordered
      |> Enum.filter(fn checkpoint ->
        day = DateTime.to_date(checkpoint.inserted_at)
        Date.compare(day, first_day) != :lt and Date.compare(day, today) != :gt
      end)
      |> Enum.uniq_by(&DateTime.to_date(&1.inserted_at))

    kept = MapSet.new(Enum.take(ordered, 20) ++ daily, & &1.id)
    Enum.reject(ordered, &MapSet.member?(kept, &1.id))
  end

  def bytes(checkpoints) do
    checkpoints |> Enum.uniq_by(& &1.sha256) |> Enum.map(& &1.size) |> Enum.sum()
  end
end
