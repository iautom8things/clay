defmodule Clay.Gates.FrameFuzzTest do
  use Clay.TestCase, async: true
  @moduletag area: :runner
  alias Clay.Gates.FrameFuzz

  setup do
    %{supervisor: start_supervised!(Task.Supervisor)}
  end

  test "seeded corpus contains malformed, truncated, joined and oversized frames" do
    opts = [seed: 36, cases: 32, max_bytes: 256, seeds: ["valid-frame"]]
    corpus = FrameFuzz.corpus(opts)
    assert corpus == FrameFuzz.corpus(opts)
    assert <<255, 254, 192, 128>> in corpus
    assert "valid-framevalid-frame" in corpus
    assert "valid-fram" in corpus
    assert Enum.any?(corpus, &(byte_size(&1) == 257))
    refute corpus == FrameFuzz.corpus(Keyword.put(opts, :seed, 37))
  end

  test "target runs arbitrary bytes through a decoder with reproducible counts", %{
    supervisor: supervisor
  } do
    opts = [cases: 256, max_bytes: 256]

    assert FrameFuzz.run(fn _ -> {:error, :invalid_frame} end, supervisor, opts) ==
             {:ok, length(FrameFuzz.corpus(opts))}
  end

  test "decoder exceptions include the exact reproducing input", %{supervisor: supervisor} do
    assert {:error, %{index: 0, input: "", reason: {:decoder_crashed, "bad frame"}}} =
             FrameFuzz.run(fn _ -> raise "bad frame" end, supervisor)
  end

  test "bounded accepted frames and untouched partial input pass", %{supervisor: supervisor} do
    opts = [cases: 32, max_bytes: 256]
    decoder = fn input -> {:ok, [input], ""} end
    assert {:ok, _count} = FrameFuzz.run(decoder, supervisor, opts)
    assert {:ok, _count} = FrameFuzz.run(fn input -> {:ok, [], input} end, supervisor, opts)
  end

  test "decoder hangs hit the per-input deadline", %{supervisor: supervisor} do
    decoder = fn _ ->
      receive do
        :never -> {:error, :invalid}
      end
    end

    assert {:error, %{reason: :decoder_timeout}} =
             FrameFuzz.run(decoder, supervisor, timeout: 10)
  end

  test "oversized decoder outputs are failures", %{supervisor: supervisor} do
    decoder = fn _ -> {:ok, [String.duplicate("x", 1000)], ""} end

    assert {:error, %{reason: :output_budget_exceeded}} =
             FrameFuzz.run(decoder, supervisor, max_output_bytes: 100)
  end

  test "decoder remainders must be a suffix of the supplied input", %{supervisor: supervisor} do
    assert {:error, %{reason: :invalid_remainder}} =
             FrameFuzz.run(fn _ -> {:ok, [], "invented bytes"} end, supervisor)

    decoder = fn
      "" -> {:ok, [], ""}
      _ -> {:ok, [], <<1>>}
    end

    assert {:error, %{index: 1, input: "00", reason: :invalid_remainder}} =
             FrameFuzz.run(decoder, supervisor)
  end

  test "oversized error details cannot evade the output budget", %{supervisor: supervisor} do
    assert {:error, %{reason: :output_budget_exceeded}} =
             FrameFuzz.run(fn _ -> {:error, String.duplicate("x", 1000)} end, supervisor,
               max_output_bytes: 100
             )
  end

  test "invalid corpus limits fail before a decoder runs" do
    assert_raise ArgumentError, "fuzz corpus exceeds its input limits", fn ->
      FrameFuzz.corpus(max_bytes: 1_048_577)
    end
  end

  test "an unexpected decoder result cannot pass", %{supervisor: supervisor} do
    assert {:error, %{reason: :invalid_decoder_result}} =
             FrameFuzz.run(fn _ -> :ok end, supervisor)
  end
end
