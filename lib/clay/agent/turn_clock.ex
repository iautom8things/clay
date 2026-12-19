defmodule Clay.Agent.TurnClock do
  @moduledoc """
  How long a turn has waited inside Clay's own tools. That time is Clay's, not
  the agent's, so the turn limit leaves it out, up to a cap. Calls that overlap
  count once. Times are monotonic milliseconds.
  """

  defstruct waited: 0, open: 0, since: nil

  @type t :: %__MODULE__{
          waited: non_neg_integer(),
          open: non_neg_integer(),
          since: integer() | nil
        }

  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc "A Clay tool call started at `at`."
  @spec enter(t(), integer()) :: t()
  def enter(%__MODULE__{open: 0} = clock, at), do: %{clock | open: 1, since: at}
  def enter(%__MODULE__{} = clock, _at), do: %{clock | open: clock.open + 1}

  @doc "A Clay tool call ended at `at`. An end with no start changes nothing."
  @spec leave(t(), integer()) :: t()
  def leave(%__MODULE__{open: 1} = clock, at),
    do: %{clock | open: 0, since: nil, waited: clock.waited + max(at - clock.since, 0)}

  def leave(%__MODULE__{open: open} = clock, _at) when open > 1, do: %{clock | open: open - 1}
  def leave(%__MODULE__{} = clock, _at), do: clock

  @doc "The time the limit leaves out at `now`: what the turn waited, at most `cap`."
  @spec credit(t(), integer(), non_neg_integer()) :: non_neg_integer()
  def credit(%__MODULE__{} = clock, now, cap) do
    running = if clock.since, do: max(now - clock.since, 0), else: 0
    min(cap, clock.waited + running)
  end

  @doc "Whether a turn due at `deadline` is out of time at `now`."
  @spec due?(t(), integer(), integer(), non_neg_integer()) :: boolean()
  def due?(%__MODULE__{} = clock, deadline, now, cap),
    do: now >= deadline + credit(clock, now, cap)
end
