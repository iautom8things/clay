defmodule ClayWeb.FitLive do
  @moduledoc """
  The fit calibration page (DESIGN.md, "Printer fit"): the first-print onboarding. The
  user prints the fit coupon, picks the tightest hole the peg slides into (and,
  optionally, presses into), and Clay saves that as the tenant's fit profile
  for the printer and material (`Clay.FitCalibration`).

  In Clay Local the user can instead photograph the coupon on the Clay mat with
  the pegs left in their holes: Clay reads the holes (`FitCalibration.read_coupon/2`)
  and picks them on the ladders for the user to check and save. What the user
  does meanwhile wins: picking holes or saving during the read drops it.
  Hosted Clay keeps to the ladders, since only its workers may read an upload.
  """
  use ClayWeb, :live_view

  require Logger

  alias Clay.{FitCalibration, Pipeline, Settings}

  @unreadable "Take another photo, or pick the holes below yourself."

  @impl Phoenix.LiveView
  def mount(_params, _session, socket) do
    scope = socket.assigns.current_scope
    printer = Settings.printer(scope, nil)

    {:ok,
     socket
     |> assign(
       page_title: "Your printer's fit",
       printers: printers(scope),
       saved: nil,
       error: nil,
       photo: nil,
       photo_queue: [],
       active_photo_id: nil
     )
     |> assign_form(%{
       "printer" => printer["id"],
       "material" => "pla",
       "slip" => "",
       "press" => ""
     })
     |> load_profiles()
     |> allow_photo()}
  end

  # A photo of the coupon on the mat is read as soon as it's up.
  defp allow_photo(socket) do
    if Clay.Hosted.enabled?() do
      assign(socket, photo?: false)
    else
      socket
      |> assign(photo?: true)
      |> allow_upload(
        :coupon_photo,
        Clay.Uploads.options(
          accept: ~w(.jpg .jpeg .png .heic .heif),
          max_entries: Clay.Uploads.max_entries(1),
          max_file_size: Clay.Uploads.max_file_size(80_000_000),
          auto_upload: true,
          progress: &photo_progress/3
        )
      )
    end
  end

  @impl Phoenix.LiveView
  def handle_event("fit_change", %{"fit" => params}, socket) do
    %{photo: photo, form: form} = socket.assigns

    {:noreply,
     socket
     |> assign(error: nil, saved: nil, photo: still_read(photo, params, form))
     |> assign_form(params)}
  end

  def handle_event("fit_photo_pick", %{"id" => id}, socket) do
    case Enum.find(socket.assigns.photo_queue, &(&1.id == id)) do
      nil ->
        {:noreply, socket}

      item ->
        {:noreply, start_reading_photo(socket, item)}
    end
  end

  def handle_event("fit_photo_remove", %{"id" => id}, socket) do
    {removed, kept} = Enum.split_with(socket.assigns.photo_queue, &(&1.id == id))
    Enum.each(removed, &File.rm(&1.path))

    active =
      if socket.assigns.active_photo_id == id,
        do: kept |> List.first() |> then(&(&1 && &1.id)),
        else: socket.assigns.active_photo_id

    {:noreply, assign(socket, photo_queue: kept, active_photo_id: active)}
  end

  def handle_event("cancel_upload", %{"ref" => ref}, socket) do
    {:noreply, cancel_upload(socket, :coupon_photo, ref)}
  end

  def handle_event("fit_save", %{"fit" => params}, socket) do
    case FitCalibration.record(socket.assigns.current_scope, params) do
      {:ok, fit} ->
        {:noreply,
         socket
         |> assign(
           error: nil,
           photo: nil,
           saved: Map.merge(fit, Map.take(params, ~w(printer material)))
         )
         |> assign_form(Map.merge(params, %{"slip" => "", "press" => ""}))
         |> load_profiles()}

      {:error, message} ->
        {:noreply,
         socket |> assign(error: message, saved: nil, photo: nil) |> assign_form(params)}
    end
  end

  # The user picked holes or saved while the photo was read: theirs stands.
  @impl Phoenix.LiveView
  def handle_async(:coupon, _result, %{assigns: %{photo: photo}} = socket)
      when photo != :reading,
      do: {:noreply, socket}

  def handle_async(:coupon, {:ok, {:ok, readings}}, socket) do
    {:noreply,
     socket
     |> assign(photo: {:read, readings})
     |> assign_form(Map.merge(socket.assigns.form.params, readings))}
  end

  def handle_async(:coupon, {:ok, {:error, message}}, socket) when is_binary(message),
    do: {:noreply, assign(socket, photo: {:error, message})}

  def handle_async(:coupon, _failed, socket),
    do: {:noreply, assign(socket, photo: {:error, @unreadable})}

  # Plug.Upload deletes the copies when this page's process ends and a HEIC photo's
  # JPEG when the read's does, so a tab closed mid-read leaves no photo behind.
  defp photo_progress(:coupon_photo, %{done?: true} = entry, socket) do
    photo = Plug.Upload.random_file!("clay-fit-photo")
    consume_uploaded_entry(socket, entry, fn %{path: tmp} -> {:ok, File.cp!(tmp, photo)} end)

    item = %{
      id: Integer.to_string(System.unique_integer([:positive, :monotonic])),
      name: entry.client_name,
      path: photo
    }

    socket = update(socket, :photo_queue, &(&1 ++ [item]))

    if socket.assigns.photo == :reading do
      {:noreply, socket}
    else
      {:noreply, start_reading_photo(socket, item)}
    end
  end

  defp photo_progress(:coupon_photo, _entry, socket), do: {:noreply, socket}

  defp start_reading_photo(socket, %{id: id, name: name, path: photo}) do
    socket
    |> forget_read()
    |> assign(active_photo_id: id, photo: :reading, saved: nil, error: nil)
    |> start_async(:coupon, fn -> read(photo, name) end)
  end

  defp read(photo, name) do
    with {:ok, image} <- readable(photo, name), do: FitCalibration.read_coupon(image, name)
  end

  defp readable(photo, name) do
    if Pipeline.heic?(name) do
      case Pipeline.to_jpeg(photo, Plug.Upload.random_file!("clay-fit-photo")) do
        {:ok, jpeg} ->
          {:ok, jpeg}

        {:error, output} ->
          Logger.warning("sips couldn't convert a HEIC photo of the fit coupon: #{output}")
          {:error, :unreadable}
      end
    else
      {:ok, photo}
    end
  end

  # Another photo replaces the holes the last one read.
  defp forget_read(%{assigns: %{photo: {:read, _}, form: form}} = socket),
    do: assign_form(socket, Map.merge(form.params, %{"slip" => "", "press" => ""}))

  defp forget_read(socket), do: socket

  # A read stands until the user picks other holes, and picking them while a
  # photo is read drops that read.
  defp still_read({:read, readings} = read, params, _form),
    do: if(picked(params) == readings, do: read)

  defp still_read(:reading, params, form),
    do: if(picked(params) == picked(form.params), do: :reading)

  defp still_read(photo, _params, _form), do: photo

  defp picked(params), do: Map.new(~w(slip press), &{&1, params[&1] || ""})

  defp assign_form(socket, params) do
    scope = socket.assigns.current_scope
    printer = Settings.printer(scope, params["printer"]) || Settings.printer(scope, nil)
    materials = FitCalibration.materials(printer)

    material =
      if Enum.any?(materials, &(elem(&1, 1) == params["material"])),
        do: params["material"],
        else: "pla"

    params = Map.merge(params, %{"printer" => printer["id"], "material" => material})

    assign(socket,
      form: to_form(params, as: :fit),
      materials: materials,
      printer: printer
    )
  end

  defp load_profiles(socket) do
    scope = socket.assigns.current_scope

    assign(socket,
      profiles: FitCalibration.profiles(scope),
      default_title: Settings.printer(scope, nil)["title"]
    )
  end

  defp printers(scope) do
    scope
    |> Settings.printers()
    |> Map.values()
    |> Enum.sort_by(& &1["title"])
    |> Enum.map(&{&1["title"], &1["id"]})
  end

  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <div id="fit-page" class="mx-auto max-w-2xl px-gutter py-8 flex flex-col gap-6">
        <.button
          id="fit-back"
          navigate={~p"/"}
          variant="plain"
          icon="hero-chevron-left"
          class="self-start"
        >
          Projects
        </.button>
        <header class="flex flex-col gap-2">
          <h1 class="text-large-title font-display">Your printer's fit</h1>
          <p class="text-body text-label-2">
            Every printer prints holes a little differently. Tell Clay how the test peg fits, and your holders, pockets and pegs come out right the first time.
          </p>
        </header>

        <.group id="fit-steps" header="Before you start">
          <.list_row
            id="fit-step-print"
            icon="k-measure"
            icon_tone="tint"
            title="Print the fit coupon"
            subtitle="A 6 mm peg and a row of labeled holes, about 30 minutes. Print it in the material you'll use."
            href={~p"/fit-coupon"}
            chevron
          />
          <.list_row
            id="fit-step-try"
            icon="hero-hand-raised"
            title="Try the peg in each upright hole"
            subtitle="Don't force it. The label under each hole is its clearance per side, in mm."
          />
        </.group>

        <.form
          for={@form}
          id="fit-form"
          phx-change="fit_change"
          phx-submit="fit_save"
          class="flex flex-col gap-6"
        >
          <.group header="Printer and material">
            <.list_row title="Printer">
              <:trailing>
                <.picker
                  id="fit-printer"
                  field={@form[:printer]}
                  options={@printers}
                  label="Printer"
                />
              </:trailing>
            </.list_row>
            <.list_row title="Material">
              <:trailing>
                <.picker
                  id="fit-material"
                  field={@form[:material]}
                  options={@materials}
                  label="Material"
                />
              </:trailing>
            </.list_row>
          </.group>

          <.photo_reader
            :if={@photo?}
            upload={@uploads.coupon_photo}
            photo={@photo}
            queue={@photo_queue}
            active_id={@active_photo_id}
          />

          <.card variant="on_canvas">
            <div class="flex flex-col gap-5">
              <fieldset id="fit-slip" class="flex flex-col gap-2">
                <legend class="text-headline">Tightest hole the peg slides into</legend>
                <p class="text-footnote text-label-2">
                  It goes in and comes out by hand. Between two holes, pick the looser one.
                </p>
                <.label_chips name="fit[slip]" prefix="slip" value={@form[:slip].value} />
              </fieldset>

              <fieldset id="fit-press" class="flex flex-col gap-2">
                <legend class="text-headline">
                  Tightest hole it presses into
                  <span class="text-label-2 font-normal">(optional)</span>
                </legend>
                <p class="text-footnote text-label-2">
                  With your thumb or a light tap, without cracking the plate.
                </p>
                <.label_chips
                  name="fit[press]"
                  prefix="press"
                  value={@form[:press].value}
                  skip="Didn't try"
                />
              </fieldset>

              <.notice :if={@error} id="fit-error" tone="fail" icon="hero-exclamation-circle-mini">
                {@error}
              </.notice>

              <.button
                id="fit-save"
                type="submit"
                variant="filled"
                size="lg"
                block
                disabled={@form[:slip].value in [nil, ""]}
              >
                Save fit for {FitCalibration.material_title(@form[:material].value)}
              </.button>
            </div>
          </.card>
        </.form>

        <div role="status" aria-live="polite">
          <.notice
            :if={@saved}
            id="fit-saved"
            tone="pass"
            icon="hero-check-circle-mini"
            title="Fit saved"
          >
            {FitCalibration.material_title(@saved["material"])} on the {Settings.printer(
              @current_scope,
              @saved["printer"]
            )["title"]} now slides at {mm(@saved["slip"])}. Clay makes your parts for this printer from now on, and your next render cuts holes and pockets to match.
          </.notice>
        </div>

        <section id="fit-profiles" aria-labelledby="fit-profiles-title" class="flex flex-col gap-3">
          <header class="flex flex-col gap-1">
            <h2 id="fit-profiles-title" class="text-title-2 font-display">Saved fits</h2>
            <p :if={@profiles != []} id="fit-in-use" class="text-footnote text-label-2">
              Clay makes your parts for the {@default_title}, the printer you saved last.
            </p>
          </header>
          <.empty_state
            :if={@profiles == []}
            id="fit-profiles-empty"
            icon="k-measure"
            title="No fits yet"
          >
            Until you save one, Clay uses its defaults: {mm(Settings.default_fit()["slip"])} to slide and {mm(
              Settings.default_fit()["press"]
            )} to press.
          </.empty_state>
          <.group :if={@profiles != []}>
            <.list_row
              :for={p <- @profiles}
              id={"fit-profile-#{p.printer}-#{p.material}"}
              title={"#{p.material_title} on the #{p.printer_title}"}
              subtitle={summary(p.fit)}
            >
              <:trailing>
                <span class="text-footnote text-label-2">{measured(p.fit["measured_at"])}</span>
              </:trailing>
            </.list_row>
          </.group>
        </section>
      </div>
    </Layouts.app>
    """
  end

  attr :upload, :any, required: true, doc: "the :coupon_photo upload"
  attr :photo, :any, doc: "nil, :reading, {:read, readings} or {:error, message}"
  attr :queue, :list, default: []
  attr :active_id, :string, default: nil

  defp photo_reader(assigns) do
    entry = Enum.find(assigns.upload.entries, & &1.valid?)

    assigns =
      assign(assigns,
        step:
          cond do
            entry -> :uploading
            assigns.photo == :reading -> :reading
            true -> :pick
          end,
        progress: entry && entry.progress / 100
      )

    ~H"""
    <div id="fit-photo" class="flex flex-col gap-3">
      <.group footer="Leave the peg in the tightest hole it slides into, not one you pressed it into, with its handle off the front edge. A second peg, if you printed one, goes in the tightest hole it presses into. Lay the coupon on the Clay mat and photograph the whole mat from straight above.">
        <.list_row
          as="label"
          id="fit-photo-pick"
          icon={@step == :pick && "hero-camera"}
          icon_tone="tint"
          title={step_title(@step, @photo)}
          subtitle={step_subtitle(@step)}
          chevron={@step == :pick}
          phx-drop-target={@upload.ref}
        >
          <:leading :if={@step != :pick}>
            <span class="grid size-7.5 flex-none place-items-center">
              <.ring value={@progress} size="md" label={step_title(@step, @photo)} />
            </span>
          </:leading>
          <.live_file_input upload={@upload} class="sr-only" />
        </.list_row>
        <.list_row
          id="fit-photo-mat"
          icon="hero-printer"
          title="Print the Clay mat"
          subtitle="Letter or A4, at 100%"
          href="/fit-coupon#clay-mat"
          chevron
        />
      </.group>

      <.group :if={@upload.entries != []} id="fit-photo-uploads">
        <.list_row
          :for={entry <- @upload.entries}
          title={entry.client_name}
          subtitle={
            case upload_errors(@upload, entry) do
              [err | _] -> upload_error(err)
              [] -> "Uploading, #{entry.progress}%"
            end
          }
        >
          <:leading>
            <.ring
              :if={upload_errors(@upload, entry) == []}
              value={entry.progress / 100}
              size="md"
              label={"Uploading #{entry.client_name}"}
            />
            <.glyph
              :if={upload_errors(@upload, entry) != []}
              name="hero-exclamation-circle"
              class="size-5 text-fail-text"
            />
          </:leading>
          <:trailing>
            <.icon_button
              icon="hero-x-mark-mini"
              label={"Cancel #{entry.client_name}"}
              size="sm"
              tooltip={false}
              phx-click="cancel_upload"
              phx-value-ref={entry.ref}
            />
          </:trailing>
        </.list_row>
      </.group>

      <.group :if={length(@queue) > 1} id="fit-photo-queue" header="Uploaded photos">
        <.list_row
          :for={item <- @queue}
          id={"fit-queued-#{item.id}"}
          title={item.name}
          subtitle={if @active_id == item.id, do: "Active working photo", else: "Queued"}
        >
          <:trailing>
            <.button
              :if={@active_id != item.id}
              size="sm"
              variant="tinted"
              phx-click="fit_photo_pick"
              phx-value-id={item.id}
            >
              Use
            </.button>
            <.badge :if={@active_id == item.id} tone="pass">Active</.badge>
            <.icon_button
              icon="hero-x-mark-mini"
              label={"Remove #{item.name}"}
              size="sm"
              tooltip={false}
              phx-click="fit_photo_remove"
              phx-value-id={item.id}
            />
          </:trailing>
        </.list_row>
      </.group>

      <div role="status" aria-live="polite">
        <.notice
          :if={match?({:read, _}, @photo)}
          id="fit-photo-read"
          tone="pass"
          icon="hero-check-circle-mini"
          title="Read from your photo"
        >
          {read_line(elem(@photo, 1))} Check the holes below, then save.
        </.notice>
        <.notice
          :if={match?({:error, _}, @photo)}
          id="fit-photo-error"
          tone="fail"
          icon="hero-exclamation-circle-mini"
          title="Clay couldn't read the coupon"
        >
          {elem(@photo, 1)}
        </.notice>
      </div>
      <.notice
        :for={
          err <- upload_errors(@upload) ++ Enum.flat_map(@upload.entries, &upload_errors(@upload, &1))
        }
        tone="fail"
      >
        {upload_error(err)}
      </.notice>
    </div>
    """
  end

  defp step_title(:pick, nil), do: "Read the holes from a photo"
  defp step_title(:pick, _photo), do: "Try another photo"
  defp step_title(:uploading, _photo), do: "Uploading the photo"
  defp step_title(:reading, _photo), do: "Reading the coupon"

  defp step_subtitle(:pick), do: "Clay finds the pegs and picks the holes for you"
  defp step_subtitle(:uploading), do: nil
  defp step_subtitle(:reading), do: "Finding the mat, the holes and the pegs"

  defp read_line(%{"slip" => slip, "press" => ""}),
    do: "Slides into #{chip_text(slip)}, press not tried."

  defp read_line(%{"slip" => slip, "press" => press}),
    do: "Slides into #{chip_text(slip)}, presses into #{chip_text(press)}."

  defp chip_text(value), do: value |> String.to_float() |> label_text()

  defp upload_error(:too_large), do: "That photo is too large."
  defp upload_error(:not_accepted), do: "Clay reads JPEG, PNG and HEIC photos."
  defp upload_error(:too_many_files), do: "One photo at a time."
  defp upload_error(_err), do: "The photo didn't upload. Try again."

  attr :name, :string, required: true
  attr :prefix, :string, required: true
  attr :value, :any, default: nil
  attr :skip, :string, default: nil

  defp label_chips(assigns) do
    assigns = assign(assigns, :labels, FitCalibration.labels())

    ~H"""
    <div class="flex flex-col gap-2">
      <.chip
        :if={@skip}
        id={"#{@prefix}-none"}
        variant="filter"
        type="radio"
        name={@name}
        value=""
        selected={@value in [nil, ""]}
        class="self-start"
      >
        {@skip}
      </.chip>
      <div class="grid grid-cols-4 gap-2 sm:grid-cols-8">
        <.chip
          :for={label <- @labels}
          id={"#{@prefix}-#{label_id(label)}"}
          variant="filter"
          type="radio"
          name={@name}
          value={label_value(label)}
          selected={selected?(@value, label)}
          class="justify-center tabular-nums"
        >
          {label_text(label)}
        </.chip>
      </div>
    </div>
    """
  end

  defp selected?(value, label) when is_binary(value) and value != "" do
    case Float.parse(value) do
      {n, ""} -> abs(n - label) < 1.0e-6
      _ -> false
    end
  end

  defp selected?(_value, _label), do: false

  defp label_value(label), do: FitCalibration.label_value(label)
  defp label_id(label), do: label_value(label) |> String.replace(".", "")

  # As printed on the coupon: 0, .05, .10.
  defp label_text(+0.0), do: "0"
  defp label_text(label), do: label |> label_value() |> String.trim_leading("0")

  defp summary(fit) do
    press =
      if "press" in FitCalibration.tried(fit),
        do: "presses at #{mm(fit["press"])}",
        else: "press not tried"

    "Slides at #{mm(fit["slip"])} · #{press}"
  end

  defp mm(value), do: "#{:erlang.float_to_binary(value * 1.0, decimals: 2)} mm"

  defp measured(nil), do: nil

  defp measured(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, at, _} -> Calendar.strftime(at, "%b %-d")
      _ -> nil
    end
  end
end
