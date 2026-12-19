defmodule ClayWeb.Markdown do
  @moduledoc """
  Markdown rendered through a fixed HTML tag, attribute and URL allowlist.

  Images render as links. An `<img>` loads the moment the message appears, so an
  agent could send data to any host in its URL without a click.
  """

  @policy [
    tags:
      ~w(p br strong em del blockquote ul ol li pre code h1 h2 h3 h4 h5 h6 hr a table thead tbody tr th td),
    tag_attributes: %{"a" => ~w(href target), "ol" => ~w(start)},
    generic_attributes: [],
    url_schemes: ~w(http https mailto),
    link_rel: "noopener noreferrer",
    strip_comments: true
  ]

  def render(text, rewrite \\ &Function.identity/1) do
    with {:ok, document} <- MDEx.parse_document(text || ""),
         {:ok, html} <-
           document
           |> MDEx.traverse_and_update(&image_to_link/1)
           |> MDEx.to_html(render: [unsafe: false]) do
      {:safe,
       MDEx.safe_html(rewrite.(html),
         sanitize: @policy,
         escape: [content: false, curly_braces_in_code: false]
       )}
    else
      _ -> text
    end
  end

  defp image_to_link(%MDEx.Image{url: url, title: title, nodes: nodes}) do
    nodes = if nodes == [], do: [%MDEx.Text{literal: url}], else: nodes
    %MDEx.Link{url: url, title: title, nodes: nodes}
  end

  defp image_to_link(node), do: node
end
