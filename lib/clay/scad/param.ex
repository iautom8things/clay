defmodule Clay.Scad.Param do
  @moduledoc false
  defstruct [:name, :value, :type, :group, :description, :min, :max, :step, :options, :line]
end
