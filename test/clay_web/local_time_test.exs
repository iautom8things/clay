defmodule ClayWeb.LocalTimeTest do
  use Clay.TestCase, async: true
  @moduletag area: :ui

  alias ClayWeb.LocalTime

  test "shifts a UTC time by the browser's offset" do
    assert LocalTime.to_local(~U[2026-10-07 04:00:00Z], -420) == ~N[2026-10-06 21:00:00]
    assert LocalTime.to_local(~U[2026-10-07 04:00:00Z], 345) == ~N[2026-10-07 09:45:00]
  end

  test "falls back to the server's clock without an offset" do
    server = NaiveDateTime.diff(NaiveDateTime.local_now(), NaiveDateTime.utc_now(), :minute)
    t = ~U[2026-10-07 04:00:00Z]

    assert NaiveDateTime.diff(LocalTime.to_local(t, nil), DateTime.to_naive(t), :minute) in [
             server,
             server + 1
           ]
  end
end
