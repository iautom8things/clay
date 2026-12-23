defmodule Clay.Uploads do
  @moduledoc "Upload caps. LiveView wants a number, so these are ones no owner reaches."

  @images ~w(.jpg .jpeg .png .webp .heic .heif)

  def max_entries, do: 10_000
  def max_file_size, do: 100_000_000_000

  def image_type?(name), do: String.downcase(Path.extname(name)) in @images
end
