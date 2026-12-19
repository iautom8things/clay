defmodule ClayWeb.UI.Glyph do
  @moduledoc """
  The one icon entry point for Kiln: Heroicons (`hero-*`) and the Kiln glyphs
  (`k-*`, DESIGN.md 3.6 and Appendix A) that the viewer needs and Heroicons
  lacks. Both draw in `currentColor` and take a Tailwind size class.
  """
  use Phoenix.Component

  @paths %{
    "k-fit" => [
      "M4 8.5V6a2 2 0 0 1 2-2h2.5M15.5 4H18a2 2 0 0 1 2 2v2.5M20 15.5V18a2 2 0 0 1-2 2h-2.5M8.5 20H6a2 2 0 0 1-2-2v-2.5",
      "m12 8 3.5 2v4L12 16l-3.5-2v-4L12 8Z"
    ],
    "k-section" => [
      "M3 12h18",
      "M6.5 9V7a2.5 2.5 0 0 1 2.5-2.5h6A2.5 2.5 0 0 1 17.5 7v2",
      {"M6.5 15v2A2.5 2.5 0 0 0 9 19.5h6a2.5 2.5 0 0 0 2.5-2.5v-2", "1.5 2.5"}
    ],
    "k-explode" => [
      "M10.2 9h3.6A1.2 1.2 0 0 1 15 10.2v3.6a1.2 1.2 0 0 1-1.2 1.2h-3.6A1.2 1.2 0 0 1 9 13.8v-3.6A1.2 1.2 0 0 1 10.2 9Z",
      "M4 4l2.8 2.8M20 4l-2.8 2.8M4 20l2.8-2.8M20 20l-2.8-2.8M4 4h3M4 4v3M20 4h-3M20 4v3M4 20h3M4 20v-3M20 20h-3M20 20v-3"
    ],
    "k-measure" => [
      "M3.5 16.5 16.5 3.5l4 4-13 13-4-4Z",
      "m7 13 1.8 1.8M10 10l1.8 1.8M13 7l1.8 1.8"
    ],
    "k-motion" => [
      "M8.5 18a2.5 2.5 0 1 1-5 0a2.5 2.5 0 0 1 5 0Z",
      "M8.5 18H16a3 3 0 0 0 0-6H8a3 3 0 0 1 0-6h7.5",
      "m13.5 3.5 2.5 2.5-2.5 2.5"
    ],
    "k-move" => [
      "M12 3v18M3 12h18M9.5 5.5 12 3l2.5 2.5M9.5 18.5 12 21l2.5-2.5M5.5 9.5 3 12l2.5 2.5M18.5 9.5 21 12l-2.5 2.5"
    ],
    "k-rotate" => ["M19.5 12a7.5 7.5 0 1 1-2.2-5.3", "M19.5 4v3.5H16"],
    "k-scale" => [
      "M4 15v5h5M4 20l6-6",
      "M20 9V4h-5M20 4l-6 6",
      "M9 9h6v6H9Z"
    ],
    "k-drop-bed" => [
      "M12 4v11.5M8.5 12 12 15.5l3.5-3.5",
      "M4 19.5h16"
    ],
    "k-center-bed" => [
      "M4 12h3.5M16.5 12H20M12 4v3.5M12 16.5V20",
      "M9.5 9.5h5v5h-5Z"
    ],
    "k-mirror" => [
      {"M12 3.5v17", "1.5 2.5"},
      "M9 7.5 4 12l5 4.5V7.5Z",
      "M15 7.5 20 12l-5 4.5V7.5Z"
    ],
    "k-flatten" => [
      "M3 16h18",
      "M6.5 16V9a2 2 0 0 1 2-2h7a2 2 0 0 1 2 2v7",
      {"M7 19.5c2-1 3.5 1 5 0s3-1 5 0", "1.5 2.2"}
    ],
    "k-dims" => [
      "M5 8.5V5h3.5M19 8.5V5h-3.5M5 15.5V19h3.5M19 15.5V19h-3.5",
      "M8.5 12h7m-5.5-1.75L8.25 12 10 13.75m4-3.5L15.75 12 14 13.75"
    ],
    "k-isolate" => [
      "M15.5 12a3.5 3.5 0 1 1-7 0a3.5 3.5 0 0 1 7 0Z",
      {"M12 3.5a8.5 8.5 0 1 1 0 17a8.5 8.5 0 0 1 0-17Z", "1.5 2.6"}
    ],
    "k-clay" => [
      "M7 9.5C7 7 9.2 5 12 5s5 2 5 4.5c0 1.3-.5 2.1-1 3 .9 1 1.5 2.3 1.5 3.6C17.5 18.8 15 20 12 20s-5.5-1.2-5.5-3.9c0-1.3.6-2.6 1.5-3.6-.5-.9-1-1.7-1-3Z"
    ],
    "k-carve" => [
      "M7 4h10a3 3 0 0 1 3 3v10a3 3 0 0 1-3 3H7a3 3 0 0 1-3-3V7a3 3 0 0 1 3-3Z",
      {"M12 7.5a4.5 4.5 0 1 1 0 9a4.5 4.5 0 0 1 0-9Z", "1.5 2.54"}
    ],
    "k-add" => [
      "M4 14h16a1.5 1.5 0 0 1 1.5 1.5v3A1.5 1.5 0 0 1 20 20H4a1.5 1.5 0 0 1-1.5-1.5v-3A1.5 1.5 0 0 1 4 14Z",
      "M8.5 5.5h7A1.5 1.5 0 0 1 17 7v7H7V7a1.5 1.5 0 0 1 1.5-1.5Z"
    ],
    "k-zone" => [
      "M7 4h10a3 3 0 0 1 3 3v10a3 3 0 0 1-3 3H7a3 3 0 0 1-3-3V7a3 3 0 0 1 3-3Z",
      "M4.5 11L11 4.5M4.5 17.5L17.5 4.5M10.5 19.5l9-9"
    ],
    "k-supports" => [
      "M4 6.5h16",
      "M7.5 6.5v12M12 6.5v12M16.5 6.5v12",
      "M5 18.5h14"
    ],
    "k-no-supports" => [
      "M7 4h10a3 3 0 0 1 3 3v10a3 3 0 0 1-3 3H7a3 3 0 0 1-3-3V7a3 3 0 0 1 3-3Z",
      "M8 8l8 8M16 8l-8 8"
    ],
    "k-bucket" => [
      "M10 4.5 17.5 12 11 18.5Q10 19.5 9 18.5L3.5 13Q2.5 12 3.5 11L10 4.5Z",
      "M3 12h14.5M6 3l4.5 4.5",
      "M20.5 15s-2 2.3-2 3.6a2 2 0 0 0 4 0c0-1.3-2-3.6-2-3.6Z"
    ]
  }

  @doc "The Kiln glyph names, for the catalog."
  def kiln_names, do: @paths |> Map.keys() |> Enum.sort()

  @doc """
  An icon: a Heroicon (`hero-*`, `-mini`, `-micro`) or a Kiln glyph (`k-*`).
  Decorative by default (`aria-hidden`); give `label` when the icon alone
  carries meaning.

  ## Examples

      <.glyph name="hero-printer" class="size-5" />
      <.glyph name="k-section" />
  """
  attr :name, :string, required: true
  attr :class, :any, default: nil
  attr :label, :string, default: nil

  def glyph(%{name: "k-" <> _} = assigns) do
    assigns = assign(assigns, :paths, Map.fetch!(@paths, assigns.name))

    ~H"""
    <svg
      class={["k-glyph", @class]}
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      stroke-width="1.5"
      stroke-linecap="round"
      stroke-linejoin="round"
      aria-hidden={@label == nil && "true"}
      role={@label && "img"}
      aria-label={@label}
    >
      <path :for={path <- @paths} d={d(path)} stroke-dasharray={dash(path)} />
    </svg>
    """
  end

  def glyph(assigns) do
    ~H"""
    <span
      class={[@name, "k-glyph", @class]}
      aria-hidden={@label == nil && "true"}
      role={@label && "img"}
      aria-label={@label}
    />
    """
  end

  defp d({path, _dash}), do: path
  defp d(path), do: path

  defp dash({_path, dash}), do: dash
  defp dash(_path), do: nil
end
