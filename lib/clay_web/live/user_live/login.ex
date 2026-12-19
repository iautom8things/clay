defmodule ClayWeb.UserLive.Login do
  use ClayWeb, :live_view

  alias Clay.Accounts
  alias Clay.Accounts.User
  alias ClayWeb.AccountComponents

  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <AccountComponents.frame
        title="Welcome back"
        subtitle="Sign in to your workbench. We'll email you a link."
      >
        <%= if @sent? do %>
          <AccountComponents.sent />
          <.button id="login-again" variant="plain" block phx-click="account_again">
            Use another email
          </.button>
        <% else %>
          <.form
            for={@form}
            id="login_form_magic"
            phx-submit="account_login"
            phx-change="account_validate"
            class="space-y-5"
          >
            <.field label="Email" for="login-email">
              <.text_field
                field={@form[:email]}
                id="login-email"
                type="email"
                label="Email"
                placeholder="you@example.com"
                autocomplete="email"
                spellcheck="false"
                required
              />
            </.field>
            <ClayWeb.HumanCheck.field id="login-turnstile" action="login" />
            <.button
              id="login-submit"
              type="submit"
              variant="filled"
              size="lg"
              block
              phx-disable-with="Sending link..."
            >
              Send sign-in link
            </.button>
          </.form>
        <% end %>
        <:footer>
          New to Clay?
          <.button id="login-register" navigate={~p"/users/register"} variant="plain" size="sm">
            Create account
          </.button>
        </:footer>
      </AccountComponents.frame>
    </Layouts.app>
    """
  end

  @impl Phoenix.LiveView
  def mount(_params, _session, socket) do
    changeset = Accounts.change_user_email(%User{}, %{}, validate_unique: false)

    {:ok,
     assign(socket, page_title: "Sign in", form: to_form(changeset, as: :user), sent?: false)}
  end

  @impl Phoenix.LiveView
  def handle_event("account_login", %{"user" => params} = payload, socket) do
    changeset = Accounts.change_user_email(%User{}, params, validate_unique: false)

    if changeset.valid? do
      result =
        with %User{} = user <-
               Accounts.get_user_by_email(Ecto.Changeset.get_field(changeset, :email)),
             :ok <-
               Clay.Admission.check_login_email(
                 user,
                 socket.assigns.client_ip,
                 payload["cf-turnstile-response"]
               ) do
          Accounts.deliver_login_instructions(user, &url(~p"/users/log-in/#{&1}"))
        end

      case result do
        # Over quota reads like an unknown address, so the form does not reveal
        # which addresses are registered.
        {:error, {:rate_limited, _}} ->
          {:noreply, socket |> clear_flash(:error) |> assign(:sent?, true)}

        {:error, _} ->
          {:noreply,
           socket
           |> put_flash(:error, "Email failed. Try again.")
           |> push_event("reset-turnstile", %{})}

        _ ->
          {:noreply, socket |> clear_flash(:error) |> assign(:sent?, true)}
      end
    else
      {:noreply, assign(socket, :form, to_form(%{changeset | action: :validate}, as: :user))}
    end
  end

  def handle_event("account_validate", %{"user" => params}, socket) do
    changeset = Accounts.change_user_email(%User{}, params, validate_unique: false)
    {:noreply, assign(socket, :form, to_form(%{changeset | action: :validate}, as: :user))}
  end

  def handle_event("account_again", _params, socket),
    do: {:noreply, assign(socket, :sent?, false)}
end
