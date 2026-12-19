defmodule ClayWeb.AbuseProtection do
  @moduledoc "Admission checks at browser and LiveView entry points."
  import Phoenix.Component, only: [assign: 3, assign: 2, to_form: 2]
  import Phoenix.LiveView, only: [attach_hook: 4, put_flash: 3]
  alias Clay.Admission

  # A page rendered before "client_ip" joined the session crashes here once and
  # reloads with it; there is no address worth guessing in the meantime.
  def on_mount(:default, _params, session, socket) do
    {:cont,
     socket
     |> assign(:client_ip, Map.fetch!(session, "client_ip"))
     |> attach_hook(:abuse_limits, :handle_event, &limit_event/3)
     |> attach_hook(:upload_limits, :handle_info, &upload_error/2)}
  end

  defp upload_error({:upload_rate_limited, reason}, socket),
    do: {:halt, put_flash(socket, :error, Admission.message(reason))}

  defp upload_error(_, socket), do: {:cont, socket}

  defp limit_event("upload_media", %{"build" => "true", "agent" => "true"}, socket),
    do: limit_event("send", %{}, socket)

  defp limit_event("account_login", params, socket) do
    params
    |> get_in(["user", "email"])
    |> Admission.request_login(socket.assigns.client_ip)
    |> admit(socket)
  end

  defp limit_event("pad_comment", %{"_target" => _}, socket), do: {:cont, socket}

  defp limit_event("pad_comment", params, socket) do
    if socket.assigns.agent in [:running, :stopping] do
      {:cont, socket}
    else
      case Admission.check(:turns, socket.assigns.current_scope, socket.assigns.client_ip) do
        :ok ->
          {:cont, socket}

        {:error, reason} ->
          text =
            case params do
              %{"comment" => %{"text" => text}} when is_binary(text) -> text
              _ -> socket.assigns.pad_comment_form[:text].value
            end

          error = Admission.message(reason)

          socket =
            socket
            |> assign(
              pad_comment_form: to_form(%{"text" => text}, as: :comment),
              pad_comment_error: error
            )
            |> put_flash(:error, error)

          if is_map(params["pin"]),
            do: {:halt, %{error: error}, socket},
            else: {:halt, socket}
      end
    end
  end

  defp limit_event(event, _params, socket)
       when event in ~w(send answer quick guide_ask fit_ask scene_fix create) do
    Admission.check(:turns, socket.assigns.current_scope, socket.assigns.client_ip)
    |> admit(socket)
  end

  defp limit_event(_event, _params, socket), do: {:cont, socket}

  defp admit(result, socket) do
    case result do
      :ok -> {:cont, socket}
      {:error, reason} -> {:halt, put_flash(socket, :error, Admission.message(reason))}
    end
  end
end
