defmodule Clay.Filaments do
  @moduledoc """
  The Bambu filament colours a colour picker offers, by line: PLA Basic, PLA
  Matte, PETG HF and ABS, the lines Clay prints with. The catalog is
  `priv/filaments/bambu_colors.json`, written from Bambu Studio's own colour
  table by `priv/filaments/build_catalog.py`, so hosted Clay has it too.

  A colour is `%{"material", "line", "name", "color"}`. The material travels
  with the hex because lines share hexes: PLA Basic Jade White and PLA Matte
  Ivory White are both `#ffffff`, and the export gives each (material, hex) its
  own slot.
  """

  @path Path.join([__DIR__, "..", "..", "priv", "filaments", "bambu_colors.json"])
  @external_resource @path
  @lines @path |> File.read!() |> Jason.decode!() |> Map.fetch!("lines")

  @popular [
    %{"material" => "pla", "line" => "PLA Basic", "name" => "Jade White", "color" => "#ffffff"},
    %{"material" => "pla", "line" => "PLA Basic", "name" => "Black", "color" => "#000000"},
    %{
      "material" => "pla_matte",
      "line" => "PLA Matte",
      "name" => "Ash Gray",
      "color" => "#9b9ea0"
    },
    %{"material" => "pla", "line" => "PLA Basic", "name" => "Orange", "color" => "#ff6a13"},
    %{"material" => "pla", "line" => "PLA Basic", "name" => "Red", "color" => "#c12e1f"},
    %{
      "material" => "pla",
      "line" => "PLA Basic",
      "name" => "Sunflower Yellow",
      "color" => "#fec600"
    },
    %{"material" => "pla", "line" => "PLA Basic", "name" => "Bambu Green", "color" => "#00ae42"},
    %{"material" => "pla", "line" => "PLA Basic", "name" => "Cobalt Blue", "color" => "#0056b8"},
    %{"material" => "pla", "line" => "PLA Basic", "name" => "Purple", "color" => "#5e43b7"},
    %{"material" => "pla", "line" => "PLA Basic", "name" => "Beige", "color" => "#f7e6de"}
  ]

  @doc "Popular Bambu filament swatches for 1-click quick recoloring."
  @spec popular() :: [map()]
  def popular, do: @popular

  @doc "Every line with its colours, in Bambu's order."
  @spec lines() :: [map()]
  def lines do
    Enum.map(@lines, fn l ->
      %{
        "material" => l["material"],
        "line" => l["line"],
        "colors" => Enum.map(l["colors"], &color(l, &1))
      }
    end)
  end

  @doc "Every colour of every line."
  @spec all() :: [map()]
  def all, do: Enum.flat_map(lines(), & &1["colors"])

  @doc "The catalog colour `hex` names in `material`'s line, or nil."
  @spec find(String.t(), String.t()) :: map() | nil
  def find(material, hex) when is_binary(hex) do
    hex = String.downcase(hex)
    Enum.find(all(), &(&1["material"] == material and &1["color"] == hex))
  end

  @doc """
  The `n` catalog colours nearest `hex` as the eye sees it (CIE L*a*b*, as the
  export names slots), nearest first. `material:` keeps to one line.
  """
  @spec nearest(String.t(), keyword()) :: [map()]
  def nearest(hex, opts \\ []) do
    target = lab(hex)
    colors = if m = opts[:material], do: Enum.filter(all(), &(&1["material"] == m)), else: all()

    colors
    |> Enum.sort_by(&{distance(lab(&1["color"]), target), &1["material"], &1["name"]})
    |> Enum.take(Keyword.get(opts, :n, 3))
  end

  @doc "Perceptual CIE L*a*b* distance between two `#rrggbb` hex colours."
  @spec color_distance(String.t(), String.t()) :: float()
  def color_distance(hex_a, hex_b), do: distance(lab(hex_a), lab(hex_b))

  defp color(line, c),
    do: %{
      "material" => line["material"],
      "line" => line["line"],
      "name" => c["name"],
      "color" => c["color"]
    }

  defp distance({l1, a1, b1}, {l2, a2, b2}),
    do: :math.sqrt((l1 - l2) ** 2 + (a1 - a2) ** 2 + (b1 - b2) ** 2)

  # sRGB to CIE L*a*b* (D65), the same conversion as clay_py.export3mf._lab.
  defp lab("#" <> hex) when byte_size(hex) == 6 do
    [r, g, b] =
      for i <- [0, 2, 4] do
        c = String.to_integer(binary_part(hex, i, 2), 16) / 255
        if c > 0.04045, do: :math.pow((c + 0.055) / 1.055, 2.4), else: c / 12.92
      end

    x = (0.4124 * r + 0.3576 * g + 0.1805 * b) / 0.95047
    y = 0.2126 * r + 0.7152 * g + 0.0722 * b
    z = (0.0193 * r + 0.1192 * g + 0.9505 * b) / 1.08883

    [fx, fy, fz] =
      Enum.map(
        [x, y, z],
        &if(&1 > 0.008856, do: :math.pow(&1, 1 / 3), else: 7.787 * &1 + 16 / 116)
      )

    {116 * fy - 16, 500 * (fx - fy), 200 * (fy - fz)}
  end

  defp lab(_), do: {0.0, 0.0, 0.0}
end
