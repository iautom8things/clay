defmodule ClayWeb.CoreComponents do
  @moduledoc """
  The one Phoenix core helper Clay still uses: changeset error translation
  for `ClayWeb.UI.Field`. Everything Clay draws comes from Kiln's library,
  `ClayWeb.UI` (docs/DESIGN.md).
  """

  @doc """
  Translates an error message using gettext.
  """
  def translate_error({msg, opts}) do
    # You can make use of gettext to translate error messages by
    # uncommenting and adjusting the following code:

    # if count = opts[:count] do
    #   Gettext.dngettext(ClayWeb.Gettext, "errors", msg, msg, count, opts)
    # else
    #   Gettext.dgettext(ClayWeb.Gettext, "errors", msg, opts)
    # end

    Enum.reduce(opts, msg, fn {key, value}, acc ->
      String.replace(acc, "%{#{key}}", fn _ -> to_string(value) end)
    end)
  end
end
