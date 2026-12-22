defmodule ClayWeb.Project.Live.HeldRequest do
  @moduledoc """
  A first message sent from the projects page with files, until it goes out.

  The project holds its text (`Clay.Projects.hold_request/3`); its files are in the
  browser tab that sent it. The composer shows the text from the first render and says
  what holds it up. `@held.state` is one of:

    * `:waiting` - the page hasn't heard from the composer's hook yet
    * `:sending` - the files are on their way
    * `:stalled` - no upload progress for a while; it still sends if the files make it
    * `:missing` - the files are gone, after a reload or in another tab
    * `:unsent`  - there were no files, and sending the text failed
    * `:draft`   - the person took over, so there's nothing to say
  """
  import Phoenix.Component, only: [assign: 2, to_form: 1]
  import Phoenix.LiveView

  alias Clay.Projects

  @stalled_after to_timeout(second: 20)

  def load(socket) do
    socket = assign(socket, held: nil, held_push: nil)

    case Projects.held_request(socket.assigns.project) do
      nil ->
        socket

      %{"id" => id, "text" => text, "files" => files} ->
        state = if files == [], do: :unsent, else: :waiting

        socket
        |> assign(composer: to_form(%{"text" => text}))
        |> attach_hook(:held_push, :after_render, &push_when_cancelled/1)
        |> put(%{id: id, text: text, files: files, state: state})
    end
  end

  @doc "Moves the held message to `state`. The ones that wait for files get a deadline."
  def put_state(%{assigns: %{held: nil}} = socket, _state), do: socket

  def put_state(%{assigns: %{held: held}} = socket, state),
    do: put(socket, %{held | state: state})

  @doc "An upload moved, so it isn't stalled."
  def progress(%{assigns: %{held: %{state: state}}} = socket) when state in [:sending, :stalled],
    do: put_state(socket, :sending)

  def progress(socket), do: socket

  @doc "Whether the handed-off files are still on their way, so a Send now would leave them."
  def uploading?(%{assigns: %{held: %{state: :sending}, send_when_attached: count}}),
    do: is_integer(count)

  def uploading?(_socket), do: false

  @doc "Claims the held message for a Send. `:gone` means another page sent it first."
  def take(%{assigns: %{held: nil}}), do: :ok

  def take(%{assigns: %{held: held, project: project}}),
    do: Projects.take_request(project, held.id)

  @doc "Puts a claimed message back after its Send was refused."
  def return(%{assigns: %{held: nil}} = socket), do: socket

  def return(%{assigns: %{held: held, project: project}} = socket) do
    stored = %{"id" => held.id, "text" => held.text, "files" => held.files}
    :ok = Projects.return_request(project, stored)
    put_state(socket, :draft)
  end

  @doc "The message went out."
  def clear(socket), do: put(socket, nil)

  # A Send that waited on the stalled files goes through when they are cancelled, so it
  # must meet `uploading?/1`.
  def event("held_retry", _params, %{assigns: %{held: %{}}} = socket) do
    socket =
      socket
      |> cancel_uploads()
      |> assign(compare_images: [], send_when_attached: length(socket.assigns.held.files))
      |> put_state(:sending)

    {:noreply, assign(socket, held_push: "composer:retry")}
  end

  # What did arrive goes along.
  def event("held_send", _params, %{assigns: %{held: %{}}} = socket) do
    socket =
      socket
      |> cancel_uploads(&(not &1.done?))
      |> assign(send_when_attached: nil)
      |> put_state(:draft)

    {:noreply, assign(socket, held_push: "composer:send")}
  end

  def event("held_missing", _params, %{assigns: %{held: %{files: [_ | _]}}} = socket),
    do: {:noreply, socket |> assign(send_when_attached: nil) |> put_state(:missing)}

  def event(_event, _params, socket), do: {:noreply, socket}

  def info(:held_stalled, %{assigns: %{held: %{state: :waiting}}} = socket),
    do: {:noreply, put_state(socket, :missing)}

  def info(:held_stalled, %{assigns: %{held: %{state: :sending}}} = socket),
    do: {:noreply, put_state(socket, :stalled)}

  def info(:held_stalled, socket), do: {:noreply, socket}

  # A cancelled upload stays in the browser's list until its channel has closed, a render
  # later. Files added or a form sent before that would take it along.
  defp push_when_cancelled(%{assigns: %{held_push: event}} = socket) when is_binary(event) do
    if Enum.all?(socket.assigns.uploads.attach.entries, & &1.done?),
      do: socket |> assign(held_push: nil) |> push_event(event, %{}),
      else: socket
  end

  defp push_when_cancelled(socket), do: socket

  defp put(socket, held) do
    if timer = socket.assigns[:held_timer], do: Process.cancel_timer(timer)

    timer =
      if (connected?(socket) and held) && held.state in [:waiting, :sending],
        do: Process.send_after(self(), :held_stalled, @stalled_after)

    assign(socket, held: held, held_timer: timer)
  end

  @doc "Drops the composer's attached files, or those `cancel?` picks."
  def cancel_uploads(socket, cancel? \\ fn _entry -> true end) do
    socket.assigns.uploads.attach.entries
    |> Enum.filter(cancel?)
    |> Enum.reduce(socket, &cancel_upload(&2, :attach, &1.ref))
  end
end
