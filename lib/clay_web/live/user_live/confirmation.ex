defmodule ClayWeb.UserLive.Confirmation do
  use ClayWeb, :live_view

  alias Clay.Accounts
  alias ClayWeb.AccountComponents

  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <AccountComponents.frame
        title={if @user.confirmed_at, do: "Your workbench awaits", else: "You're almost in"}
        subtitle="Confirm this is you, then open your projects."
      >
        <p id="confirmation-email" class="text-headline break-all">{@user.email}</p>
        <.form
          for={@form}
          id="confirmation_form"
          phx-submit="account_confirm"
          action={~p"/users/log-in"}
          phx-trigger-action={@trigger_submit}
          class="space-y-4"
        >
          <input type="hidden" name={@form[:token].name} value={@form[:token].value} />
          <.field label="Keep me signed in on this device" for="remember-me" layout="inline">
            <.switch
              id="remember-me"
              name="user[remember_me]"
              value="true"
              checked={@remember_me}
              label="Keep me signed in on this device"
            />
          </.field>
          <.button
            id="confirm-submit"
            type="submit"
            variant="filled"
            size="lg"
            block
            phx-disable-with="Signing in..."
          >
            Sign in
          </.button>
        </.form>
        <:footer>
          <.button id="confirmation-back" navigate={~p"/users/log-in"} variant="plain" size="sm">
            Use another email
          </.button>
        </:footer>
      </AccountComponents.frame>
    </Layouts.app>
    """
  end

  @impl Phoenix.LiveView
  def mount(%{"token" => token}, _session, socket) do
    if user = Accounts.get_user_by_magic_link_token(token) do
      {:ok,
       assign(socket,
         page_title: "Confirm sign-in",
         user: user,
         form: to_form(%{"token" => token}, as: :user),
         trigger_submit: false,
         remember_me: false
       )}
    else
      {:ok,
       socket
       |> put_flash(:error, "Link expired or used. Try again.")
       |> push_navigate(to: ~p"/users/log-in")}
    end
  end

  @impl Phoenix.LiveView
  def handle_event("account_confirm", %{"user" => params}, socket) do
    {:noreply,
     assign(socket,
       form: to_form(params, as: :user),
       trigger_submit: true,
       remember_me: params["remember_me"] == "true"
     )}
  end
end
