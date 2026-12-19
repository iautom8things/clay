defmodule ClayWeb.UI.Switch do
  @moduledoc """
  The switch (DESIGN.md 5.4): 51 × 31, on is `pass` green. A real
  `<input type="checkbox" switch>` sits on top of the drawn one, so iOS gives
  its haptic, and a hidden input sends the off value in forms.
  """
  use Phoenix.Component

  alias Phoenix.HTML.FormField

  @doc """
  An on/off switch. In a form it sends `value` when on and `unchecked_value`
  when off. `label` is the accessible name; put the switch in a `list_row`'s
  trailing slot (with `as="label"` on the row to make the whole row a target)
  or a `field` with `layout="inline"`.

  ## Examples

      <.switch name="supports" checked={@supports} label="Supports" />
      <.switch name="mirror" value="1" unchecked_value="0" checked={@mirror == 1} label="Mirror" />
  """
  attr :field, FormField, default: nil
  attr :id, :string, default: nil
  attr :name, :string, default: nil
  attr :checked, :boolean, default: nil
  attr :value, :string, default: "true"
  attr :unchecked_value, :string, default: "false"
  attr :label, :string, required: true
  attr :class, :any, default: nil
  attr :rest, :global, include: ~w(disabled form)

  def switch(assigns) do
    assigns =
      case assigns.field do
        %FormField{} = f ->
          assign(assigns,
            id: assigns.id || f.id,
            name: assigns.name || f.name,
            checked:
              if(assigns.checked == nil,
                do: Phoenix.HTML.Form.normalize_value("checkbox", f.value),
                else: assigns.checked
              )
          )

        nil ->
          assigns
      end

    ~H"""
    <span class={["k-switch", @class]}>
      <input :if={@name} type="hidden" name={@name} value={@unchecked_value} />
      <input
        id={@id}
        type="checkbox"
        role="switch"
        switch
        name={@name}
        value={@value}
        checked={@checked}
        aria-label={@label}
        {@rest}
      />
      <span class="k-switch-track" aria-hidden="true"></span>
    </span>
    """
  end
end
