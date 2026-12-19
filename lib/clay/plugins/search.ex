defmodule Clay.Plugins.Search do
  @moduledoc """
  BM25 (k1 = 1.2, b = 0.75) over one document per plugin (docs/PLUGINS.md
  4.14): id, title and keywords three times, summary twice, the examples'
  `say` and the category once. Tokens are lowercase `[a-z0-9]+` runs without
  stop words, and a trailing `ing`, `ed`, `es` or `s` comes off words longer
  than 4 letters.
  """

  @k1 1.2
  @b 0.75
  @limit 5
  @stop ~w(a an the this that it for of to with and my on in make please can you add put give want need i me is are so)

  @type index :: %{
          docs: [{map(), %{String.t() => pos_integer()}, non_neg_integer()}],
          df: map(),
          avgdl: float()
        }

  @doc "An index of `manifests`, built once per registry load."
  @spec index([map()]) :: index()
  def index(manifests) do
    docs =
      for m <- manifests do
        tokens = document(m)
        {m, Enum.frequencies(tokens), length(tokens)}
      end

    df =
      docs
      |> Enum.flat_map(fn {_m, tf, _len} -> Map.keys(tf) end)
      |> Enum.frequencies()

    avgdl =
      case docs do
        [] -> 1.0
        _ -> Enum.sum(Enum.map(docs, &elem(&1, 2))) / length(docs)
      end

    %{docs: docs, df: df, avgdl: max(avgdl, 1.0)}
  end

  @doc "Up to 5 `{manifest, score}` with a score above 0, best first. `kind` limits the kind."
  @spec search(index(), String.t(), String.t() | nil) :: [{map(), float()}]
  def search(%{docs: docs, df: df, avgdl: avgdl}, query, kind \\ nil) do
    terms = query |> tokens() |> Enum.uniq()
    n = length(docs)

    docs
    |> Enum.filter(fn {m, _tf, _len} -> is_nil(kind) or m["kind"] == kind end)
    |> Enum.map(fn {m, tf, len} ->
      score =
        Enum.reduce(terms, 0.0, fn term, acc ->
          case tf[term] do
            nil ->
              acc

            f ->
              d = df[term]
              idf = :math.log(1 + (n - d + 0.5) / (d + 0.5))
              acc + idf * f * (@k1 + 1) / (f + @k1 * (1 - @b + @b * len / avgdl))
          end
        end)

      {m, score}
    end)
    |> Enum.filter(fn {_m, score} -> score > 0 end)
    |> Enum.sort_by(fn {m, score} -> {-score, m["id"]} end)
    |> Enum.take(@limit)
  end

  defp document(m) do
    three = Enum.join([m["id"], m["title"] | List.wrap(m["keywords"])], " ")
    says = for %{"say" => say} <- List.wrap(m["examples"]), do: say

    (List.duplicate(tokens(three), 3) ++
       List.duplicate(tokens(m["summary"] || ""), 2) ++
       [tokens(Enum.join(says, " ")), tokens(m["category"] || "")])
    |> List.flatten()
  end

  @doc "The tokens of `text` as search sees them."
  @spec tokens(String.t()) :: [String.t()]
  def tokens(text) do
    ~r/[a-z0-9]+/
    |> Regex.scan(String.downcase(text || ""))
    |> List.flatten()
    |> Enum.reject(&(&1 in @stop))
    |> Enum.map(&stem/1)
  end

  defp stem(word) when byte_size(word) > 4 do
    Enum.find_value(~w(ing ed es s), word, fn suffix ->
      if String.ends_with?(word, suffix), do: String.replace_suffix(word, suffix, "")
    end)
  end

  defp stem(word), do: word
end
