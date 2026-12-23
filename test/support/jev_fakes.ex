defmodule Clay.JevFakes do
  @moduledoc "Stubbed Jev answers for the template router."

  @doc "An answer to the router's questions, one per template."
  def templates(scores \\ %{}) do
    %{
      "model" => "typesafe/jev-1.13-20260917",
      "answers" =>
        Map.new(
          Clay.Templates.list(),
          &{&1["name"], %{"type" => "noul", "noul" => Map.get(scores, &1["name"], 0.02)}}
        )
    }
  end

  @doc "Options for a Jev that answers every request with `body`, after running `before`."
  def endpoint(body, status \\ 200, before \\ fn -> :ok end) do
    [
      api_key: "fake-key",
      plug: fn conn ->
        before.()

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(status, Jason.encode!(body))
      end
    ]
  end
end
