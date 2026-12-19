defmodule Clay.Observability.Aggregate do
  @moduledoc false

  def add(series, sample) do
    key = {sample.name, sample.labels}

    Map.update(
      series,
      key,
      Map.merge(Map.delete(sample, :value), %{
        count: 1,
        sum: sample.value,
        min: sample.value,
        max: sample.value,
        last: sample.value,
        samples: [sample.value]
      }),
      fn aggregate ->
        %{
          aggregate
          | count: aggregate.count + 1,
            sum: aggregate.sum + sample.value,
            min: min(aggregate.min, sample.value),
            max: max(aggregate.max, sample.value),
            last: sample.value,
            samples: Enum.take([sample.value | aggregate.samples], 150)
        }
      end
    )
  end
end
