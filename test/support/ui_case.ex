defmodule ClayWeb.UICase do
  @moduledoc """
  Render tests for `ClayWeb.UI` components: `~H` with every component
  imported, and `find/2` to query the rendered HTML with a CSS selector.
  """
  use ExUnit.CaseTemplate

  using do
    quote do
      @before_compile Clay.TestTiers
      import Phoenix.Component
      import Phoenix.LiveViewTest
      import ClayWeb.UICase

      use ClayWeb.UI

      alias Phoenix.LiveView.JS
    end
  end

  @doc "The elements of `html` that match `selector`."
  def find(html, selector) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> Enum.to_list()
  end

  @doc "The value of `attr` on the first element matching `selector`."
  def attr_of(html, selector, attr) do
    case find(html, selector) do
      [el | _] -> el |> LazyHTML.attribute(attr) |> List.first()
      [] -> nil
    end
  end
end
