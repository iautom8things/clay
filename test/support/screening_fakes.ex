defmodule Clay.ScreeningFakes do
  @moduledoc false
  @behaviour Plug
  alias Clay.Screening.{Categories, Jev, Moderation}

  @impl Plug
  def init(handler), do: handler

  @impl Plug
  def call(conn, handler), do: handler.(conn)

  @doc "A Jev answer to the template router's questions, one per template."
  def jev_templates(scores \\ %{}) do
    %{
      "model" => "typesafe/jev-1.13-20260917",
      "answers" =>
        Map.new(
          Clay.Templates.list(),
          &{&1["name"], %{"type" => "noul", "noul" => Map.get(scores, &1["name"], 0.02)}}
        )
    }
  end

  @doc """
  A Jev endpoint for screening and the template router together: questions
  about templates get `jev_templates(scores)`, screening gets an all-clear.
  `before_route`, when given, runs before a router answer (to hold it).
  """
  def jev_router(scores, before_route \\ fn -> :ok end) do
    [
      api_key: "fake-key",
      plug: fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        questions = Map.keys(Jason.decode!(body)["questions"])

        answer =
          if Enum.any?(Clay.Templates.list(), &(&1["name"] in questions)) do
            before_route.()
            jev_templates(scores)
          else
            jev()
          end

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, Jason.encode!(answer))
      end
    ]
  end

  def jev(scores \\ %{}) do
    %{
      "model" => "typesafe/jev-1.13-20260917",
      "answers" =>
        Map.new(
          Categories.keys(),
          &{&1, %{"type" => "noul", "noul" => Map.get(scores, &1, 0.01)}}
        )
    }
  end

  def moderation(flags \\ %{}) do
    flags = Map.new(Moderation.categories(), &{&1, Map.get(flags, &1, false)})

    %{
      "model" => Moderation.model(),
      "id" => "modr-fake",
      "results" => [
        %{
          "flagged" => Enum.any?(flags, fn {_, value} -> value == true end),
          "categories" => flags,
          "category_scores" => Map.new(flags, fn {k, v} -> {k, if(v, do: 0.99, else: 0.01)} end),
          "category_applied_input_types" => Map.new(flags, fn {k, _} -> {k, ["text"]} end)
        }
      ]
    }
  end

  def endpoint(body, status \\ 200) do
    [
      api_key: "fake-key",
      plug: fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(status, Jason.encode!(body))
      end
    ]
  end

  def results(scores \\ %{}, flags \\ %{}) do
    {:ok, j} = Jev.screen("fake", endpoint(jev(scores)))
    {:ok, m} = Moderation.screen("fake", [], endpoint(moderation(flags)))
    {j, m}
  end
end
