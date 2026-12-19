defmodule ClayWeb.LongpollFallbackTest do
  # shared: application config hosted is global
  use Clay.TestCase, async: false
  @moduletag area: :ui
  @moduletag :integration
  import Phoenix.LiveViewTest

  @tag spec: "clay.local_service.transport"
  test "the app client ignores a saved fallback locally and retains it on hosted" do
    assert {output, 0} =
             System.cmd("node", ["test/browser/local_service_transport.mjs"],
               stderr_to_stdout: true
             )

    assert output =~ "2 saved-preference cases passed"
  end

  @tag spec: "clay.local_service.transport"
  test "the app layout enables fallback only for hosted Clay" do
    previous = Application.fetch_env(:clay, :hosted)

    try do
      for hosted <- [false, true] do
        Application.put_env(:clay, :hosted, hosted)

        document =
          ClayWeb.Layouts.app(%{
            __changed__: nil,
            flash: %{},
            class: nil,
            current_scope: nil,
            inner_block: [%{inner_block: fn _, _ -> "" end}]
          })
          |> rendered_to_string()
          |> LazyHTML.from_fragment()

        assert Enum.count(LazyHTML.query(document, "main[data-longpoll-fallback]")) ==
                 if(hosted, do: 1, else: 0)
      end
    after
      case previous do
        {:ok, value} -> Application.put_env(:clay, :hosted, value)
        :error -> Application.delete_env(:clay, :hosted)
      end
    end
  end
end
