defmodule Clay.Hardware.Sources do
  @moduledoc """
  Where to buy a BOM line (docs/ASSEMBLY.md 2.5): the catalog's `sources`
  for its item or stock length, plus an Amazon search link built from the
  buy text (Clay never stores Amazon product ids), the one to buy from, and
  how many packs that takes.

  The pick: Bambu Maker's Supply when it has the part in stock, unless the
  design goes outdoors and Bambu's is carbon steel (it rusts), then
  McMaster-Carr when it has a part number, then the Amazon search. A line
  that passed over Bambu says why in its `note`.
  """

  @vendors %{"bambu" => "Bambu", "mcmaster" => "McMaster-Carr", "amazon" => "Amazon search"}

  @doc """
  `%{"sources", "buy_from", "packs", "note"}` for `count` of `item` at
  `length` (mm or nil), bought as `buy`. `outdoor` is the design's.
  """
  @spec pick(map() | nil, number() | nil, String.t(), pos_integer(), boolean()) :: map()
  def pick(item, length, buy, count, outdoor) do
    sources = catalog(item, length) ++ [amazon(buy)]
    bambu = Enum.find(sources, &(&1["vendor"] == "bambu"))
    rusts = outdoor and bambu != nil and bambu["material"] =~ "carbon steel"
    out_of_stock = bambu != nil and bambu["in_stock"] == false

    buy_from =
      if bambu && !rusts && !out_of_stock,
        do: bambu,
        else: Enum.find(sources, &(&1["vendor"] == "mcmaster")) || List.last(sources)

    %{
      "sources" => sources,
      "buy_from" => buy_from,
      "packs" => packs(count, buy_from["pack"]),
      "note" => note(bambu, buy_from, rusts, out_of_stock)
    }
  end

  defp catalog(nil, _length), do: []

  defp catalog(%{"lengths" => [_ | _] = lengths}, length) when is_number(length) do
    case Enum.find(lengths, &(abs(&1["mm"] - length) < 1.0e-6)) do
      %{"sources" => sources} -> sources
      _ -> []
    end
  end

  defp catalog(item, _length), do: item["sources"] || []

  @doc "An Amazon search for the buy text: a link that never goes stale."
  @spec amazon(String.t()) :: map()
  def amazon(buy) do
    query =
      buy
      |> String.replace(~r/\s*\([^)]*\)/, "")
      |> String.replace(~r/,|\s\/\s/, " ")
      |> String.split()
      |> Enum.join(" ")

    %{
      "vendor" => "amazon",
      "url" => "https://www.amazon.com/s?" <> URI.encode_query(%{"k" => query}),
      "pack" => nil,
      "fit" => "search"
    }
  end

  defp packs(_count, nil), do: nil
  defp packs(count, pack), do: div(count + pack - 1, pack)

  defp note(nil, _buy_from, _rusts, _oos), do: nil

  defp note(bambu, _buy_from, true, _oos),
    do:
      "Bambu #{bambu["code"]} is #{bambu["material"]}, which rusts, and this design goes outdoors: buy stainless."

  defp note(bambu, _buy_from, _rusts, true),
    do: "Bambu #{bambu["code"]} was out of stock on #{bambu["checked"]}."

  defp note(bambu, bambu, _rusts, _oos) do
    if bambu["differs"], do: "Bambu #{bambu["code"]} is #{bambu["differs"]}."
  end

  defp note(_bambu, _buy_from, _rusts, _oos), do: nil

  @doc "`\"Bambu AA188\"`, `\"McMaster-Carr 92125A130\"`, `\"Amazon search\"`."
  @spec name(map()) :: String.t()
  def name(%{"vendor" => vendor} = source) do
    Enum.join(Enum.reject([@vendors[vendor] || vendor, source["code"]], &is_nil/1), " ")
  end

  @doc "`\"1 pack of 20, $1.18\"`, or nil for a source without packs."
  @spec packs_text(map()) :: String.t() | nil
  def packs_text(%{"packs" => packs, "buy_from" => %{"pack" => pack} = source})
      when is_integer(packs) do
    price =
      source["price_usd"] &&
        ", $#{:erlang.float_to_binary(packs * source["price_usd"] * 1.0, decimals: 2)}"

    "#{packs} #{if packs == 1, do: "pack", else: "packs"} of #{pack}#{price}"
  end

  def packs_text(_line), do: nil

  @doc "Where a BOM line is bought: `\"Bambu AA188, 1 pack of 20, $1.18: <url>\"`."
  @spec buy_text(map()) :: String.t()
  def buy_text(%{"buy_from" => source} = line) do
    head = Enum.reject([name(source), packs_text(line)], &is_nil/1) |> Enum.join(", ")
    "#{head}: #{source["url"]}"
  end
end
