defmodule ClayWeb.Project.TunePanel do
  @moduledoc """
  The Tune section (DESIGN.md 7.5): the object being tuned as a picker chip,
  then its parameters in groups, each a field with a humanized name, an exact
  value you can type, a slider and the help from the model's comment. 0/1 and
  booleans are switches, options are pickers, strings are text fields. A
  change goes out as the `param` event and re-renders at once; Render, the
  slicer and the STL live in the header menu and the Print sheet.

  A fixture or context object with a size of its own (library, shape, traced
  outline) shows that size instead, through `ClayWeb.SceneComponents.size_form/1`.
  """
  use ClayWeb, :html

  alias Clay.{Scene, Studio}
  alias Clay.Scene.{Object, Volume}
  alias ClayWeb.SceneComponents

  attr :read_only, :boolean, default: false

  attr :tune_objects, :list, required: true, doc: "what the picker offers"
  attr :tune_id, :string, default: nil, doc: "the scad object whose parameters show"
  attr :tune_size, :any, default: nil, doc: "a selected object with a size of its own"
  attr :scad_objects, :list, required: true
  attr :params, :list, required: true, doc: "Clay.Studio.params/2"
  attr :objects, :list, required: true
  attr :project, :any, required: true
  attr :library, :list, required: true
  attr :bboxes, :map, required: true

  def panel(assigns) do
    shown = (assigns.tune_size && assigns.tune_size.id) || assigns.tune_id

    assigns =
      assign(assigns,
        shown: Enum.find(assigns.tune_objects, &(&1.id == shown)),
        part: Enum.find(assigns.scad_objects, &(&1.id == assigns.tune_id))
      )

    ~H"""
    <div
      id="tune-tab"
      class="flex-1 min-h-0 overflow-y-auto overscroll-contain px-gutter pt-2 pb-[max(env(safe-area-inset-bottom),1.5rem)] space-y-6"
    >
      <div :if={@shown && length(@tune_objects) > 1} class="flex items-center">
        <.menu id="tune-picker" label="Object to tune" placement="bottom-start" class="rounded-full">
          <:trigger>
            <.chip variant="picker" dot={@shown.color}>{@shown.name}</.chip>
          </:trigger>
          <:item
            :for={o <- @tune_objects}
            id={"tune-pick-#{o.id}"}
            label={o.name}
            checked={o.id == @shown.id}
            phx-click="tune_pick"
            phx-value-id={o.id}
          />
        </.menu>
      </div>

      <.notice :if={@read_only} id="tune-read-only" tone="note">This view is read-only</.notice>

      <.fields :if={@tune_size} read_only={@read_only}>
        <SceneComponents.size_form
          object={@tune_size}
          read_only={@read_only}
          library={@library}
          bbox={@bboxes[@tune_size.id]}
        />
      </.fields>

      <div :if={!@tune_size} class="space-y-6">
        <ClayWeb.PluginComponents.tune_note
          :if={@part && !@read_only}
          source={@part}
          objects={@objects}
          project={@project}
        />

        <.empty_state
          :if={@scad_objects == []}
          id="tune-empty"
          icon="hero-adjustments-horizontal"
          title="Nothing to tune yet"
        >
          A part's sizes show here once it has a model. Ask Claude for one, or add a New part in Objects.
        </.empty_state>

        <.empty_state
          :if={@scad_objects != [] and @params == []}
          id="tune-empty"
          icon="hero-adjustments-horizontal"
          title="No parameters yet"
        >
          Ask Claude to expose the sizes you want to change here.
          <:actions>
            <.disclosure id="tune-hint" title="How a model gets parameters" class="text-left w-full">
              <p class="text-footnote text-label-2">
                A top-level number with a range comment shows here as a slider, with the comment above it as its name:
              </p>
              <pre class="font-mono text-footnote bg-fill-3 rounded-tile p-2 mt-2 overflow-x-auto">{"// Width of the base\nwidth = 60; // [5:0.5:300]"}</pre>
            </.disclosure>
          </:actions>
        </.empty_state>

        <.fields class="space-y-6" read_only={@read_only}>
          <.form
            :for={{group, i} <- Enum.with_index(groups(@params))}
            for={%{}}
            id={"tune-form-#{i}"}
            phx-change={!@read_only && "param"}
            phx-submit={!@read_only && "param"}
          >
            <.group header={hd(group).group}>
              <.param_input :for={p <- group} param={p} />
            </.group>
          </.form>
        </.fields>
      </div>
    </div>
    """
  end

  attr :class, :any, default: nil
  attr :read_only, :boolean, required: true
  slot :inner_block, required: true

  # A disabled fieldset disables every input and button in it.
  defp fields(assigns) do
    ~H"""
    <fieldset :if={@read_only} disabled class={["read-only-fields", @class]}>
      {render_slot(@inner_block)}
    </fieldset>
    <%= if !@read_only do %>
      {render_slot(@inner_block)}
    <% end %>
    """
  end

  @doc "Tune state for a scene, without changing the page selection."
  def state(project, scene, selected, tune_id) do
    objects = scene.objects

    selected =
      case Scene.get(scene, selected || "") do
        %Object{role: "volume"} = v -> Volume.of(scene, v)
        _ -> selected
      end

    scad =
      objects
      |> Enum.filter(&(&1.source["type"] == "scad"))
      |> ClayWeb.PluginComponents.tune_sources(objects)

    scad? = &Enum.any?(scad, fn o -> o.id == &1 end)
    tuned = ClayWeb.PluginComponents.tune_target(objects, selected)

    sized =
      Enum.filter(
        objects,
        &(&1.role not in ~w(reference volume) and
            &1.source["type"] in ~w(library primitive outline))
      )

    tune_id =
      cond do
        tuned && scad?.(tuned) -> tuned
        tune_id && scad?.(tune_id) -> tune_id
        part = Enum.find(scad, &(&1.role == "part")) -> part.id
        true -> nil
      end

    %{
      tune_id: tune_id,
      scad_objects: scad,
      tune_objects: scad ++ sized,
      tune_size: Enum.find(sized, &(&1.id == selected)),
      params: if(tune_id, do: Studio.params(project, tune_id), else: [])
    }
  end

  @doc """
  One `Clay.Scad.params/1` parameter as its input: a switch for 0/1, a picker
  for options, a slider for a number, a text field for a string.
  """
  attr :param, :map, required: true

  # A 0/1 integer (`cleat = 0; // [0:1:1]`) is a switch, not a two-stop slider.
  def param_input(
        %{param: %{type: :number, options: nil, value: v, min: lo, max: hi, step: s}} = assigns
      )
      when is_integer(v) and lo == 0 and hi == 1 and s == 1 do
    assigns = with_words(assigns)

    ~H"""
    <.list_row as="label" title={@label} subtitle={@help}>
      <:trailing>
        <.switch
          name={@param.name}
          value="1"
          unchecked_value="0"
          checked={@param.value == 1}
          label={@label}
        />
      </:trailing>
    </.list_row>
    """
  end

  def param_input(%{param: %{type: :number, options: [_ | _]}} = assigns) do
    assigns = with_words(assigns)

    ~H"""
    <.list_row title={@label} subtitle={@help}>
      <:trailing>
        <.picker
          name={@param.name}
          value={to_string(@param.value)}
          options={Enum.map(@param.options, &to_string/1)}
          label={@label}
        />
      </:trailing>
    </.list_row>
    """
  end

  def param_input(%{param: %{type: :number}} = assigns) do
    assigns = with_words(assigns)

    ~H"""
    <div class="px-4 py-3">
      <.slider
        id={"param-#{@param.name}"}
        name={@param.name}
        label={@label}
        help={@help}
        value={@param.value}
        min={@param.min}
        max={@param.max}
        step={@param.step}
        unit={@unit}
        editable
      />
    </div>
    """
  end

  def param_input(%{param: %{type: :bool}} = assigns) do
    assigns = with_words(assigns)

    ~H"""
    <.list_row as="label" title={@label} subtitle={@help}>
      <:trailing>
        <.switch name={@param.name} checked={@param.value} label={@label} />
      </:trailing>
    </.list_row>
    """
  end

  def param_input(%{param: %{type: :string, options: [_ | _]}} = assigns) do
    assigns = with_words(assigns)

    ~H"""
    <.list_row title={@label} subtitle={@help}>
      <:trailing>
        <.picker name={@param.name} value={@param.value} options={@param.options} label={@label} />
      </:trailing>
    </.list_row>
    """
  end

  def param_input(%{param: %{type: :string}} = assigns) do
    assigns = with_words(assigns)

    ~H"""
    <div class="px-4 py-3">
      <.field label={@label} for={"param-#{@param.name}"} help={@help}>
        <.text_field
          id={"param-#{@param.name}"}
          name={@param.name}
          value={@param.value}
          label={@label}
          autocomplete="off"
          phx-debounce="500"
        />
      </.field>
    </div>
    """
  end

  defp with_words(%{param: p} = assigns) do
    {label, help} = words(p.name, p.description)
    assign(assigns, label: label, help: help, unit: unit(p))
  end

  @doc "Parameters in runs of the same group, in source order."
  def groups(params), do: Enum.chunk_by(params, & &1.group)

  @doc """
  A parameter's name and help from its variable name and the comment above it
  (DESIGN.md 3.9). A short comment is the name; a comment with a comma, colon
  or a closing parenthesis splits into the name and the help; a long one is
  help under the humanized variable name.

      iex> ClayWeb.Project.TunePanel.words("stand_h", "Stand height, to the tops of its corners")
      {"Stand height", "To the tops of its corners"}
      iex> ClayWeb.Project.TunePanel.words("league2", nil)
      {"League 2", nil}
  """
  def words(name, description) do
    d = description && String.trim(description)

    cond do
      d in [nil, ""] ->
        {humanize(name), nil}

      m = Regex.run(~r/^([^,:;()]{2,40}?)\s*[,:;]\s*(.+)$/u, d) ->
        [_, label, help] = m
        {upcase_first(label), upcase_first(help)}

      m = Regex.run(~r/^([^,:;()]{2,40}?)\s*\(([^()]+)\)\s*$/u, d) ->
        [_, label, help] = m
        {upcase_first(label), upcase_first(help)}

      String.length(d) <= 40 and not String.contains?(d, ["(", ")"]) ->
        {upcase_first(d), nil}

      true ->
        {humanize(name), upcase_first(d)}
    end
  end

  @doc """
  The unit a number parameter is in, guessed from its name and comment:
  `"°"`, `"%"`, `"mm"`, or nil for counts, shares and ratios.
  """
  def unit(%{name: name, description: description}) do
    text = String.downcase("#{description} #{name}")

    cond do
      text =~ ~r/degree|°|\bangle|\blean\b|\btilt/ ->
        "°"

      text =~ ~r/percent|%/ ->
        "%"

      text =~ ~r/\bshare\b|\bratio\b|number of|\bcount\b|fraction|_frac\b|_ratio\b|_n\b|\bn_/ ->
        nil

      text =~ unit_mm() ->
        "mm"

      true ->
        nil
    end
  end

  defp unit_mm,
    do:
      ~r/\bmm\b|height|width|length|depth|thick|diameter|radius|\bgap\b|margin|clearance|\bsize\b|\btall\b|\bwide\b|\bdeep\b|chamfer|fillet|\bwall|offset|\binset|\blip\b|\brim\b|_[hwdtlrz]\b|_len\b|_size\b/

  defp humanize(name) do
    name
    |> to_string()
    |> String.replace("_", " ")
    |> String.replace(~r/([a-z])(\d)/, "\\1 \\2")
    |> String.trim()
    |> upcase_first()
  end

  defp upcase_first(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest
  defp upcase_first(s), do: s
end
