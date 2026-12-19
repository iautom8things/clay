defmodule ClayWeb.UserLive.Registration do
  use ClayWeb, :live_view

  alias Clay.{Accounts, Admission, Turnstile}
  alias Clay.Accounts.User
  alias ClayWeb.AccountComponents

  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <AccountComponents.frame
        title="Make something yours"
        subtitle="Create your Clay account with an email link. No password to remember."
      >
        <%= if @sent_email do %>
          <AccountComponents.sent email={@sent_email} />
          <.button id="registration-sign-in" navigate={~p"/users/log-in"} variant="plain" block>
            Send another link
          </.button>
        <% else %>
          <.form
            for={@form}
            id="registration_form"
            phx-submit="account_register"
            phx-change="account_validate"
            class="space-y-5"
          >
            <.field label="Email" for="registration-email">
              <.text_field
                field={@form[:email]}
                id="registration-email"
                type="email"
                label="Email"
                placeholder="you@example.com"
                autocomplete="email"
                spellcheck="false"
                required
              />
            </.field>
            <ClayWeb.HumanCheck.field id="registration-turnstile" action="signup" />
            <.notice :if={!@challenge_available} id="registration-unavailable" tone="warn">
              Account signup is unavailable. Please try again later.
            </.notice>
            <.notice :if={@admission_error} id="registration-error" tone="fail" role="alert">
              {@admission_error}
            </.notice>
            <.button
              id="register-submit"
              disabled={!@challenge_available}
              type="submit"
              variant="filled"
              size="lg"
              block
              phx-disable-with="Creating account..."
            >
              Create account
            </.button>
          </.form>
        <% end %>
        <:footer>
          Already have an account?
          <.button id="registration-login" navigate={~p"/users/log-in"} variant="plain" size="sm">
            Sign in
          </.button>
        </:footer>
      </AccountComponents.frame>
    </Layouts.app>
    """
  end

  @impl Phoenix.LiveView
  def mount(_params, _session, %{assigns: %{current_scope: %{user: user}}} = socket)
      when not is_nil(user) do
    {:ok, redirect(socket, to: ~p"/")}
  end

  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(
       page_title: "Create account",
       sent_email: nil,
       challenge_available: Turnstile.available?(),
       admission_error: nil
     )
     |> assign_form(Accounts.change_user_email(%User{}, %{}, validate_unique: false))}
  end

  @impl Phoenix.LiveView
  def handle_event("account_register", %{"user" => params} = payload, socket) do
    result =
      with :ok <-
             Admission.authorize(
               :signup,
               socket.assigns.current_scope,
               socket.assigns.client_ip,
               payload["cf-turnstile-response"]
             ),
           do: Accounts.register_user(params)

    case result do
      {:ok, user} ->
        case Accounts.deliver_login_instructions(user, &url(~p"/users/log-in/#{&1}")) do
          {:ok, _} ->
            {:noreply, assign(socket, :sent_email, user.email)}

          {:error, _} ->
            {:noreply,
             socket
             |> put_flash(
               :error,
               "Account created. Retry sign-in."
             )
             |> push_navigate(to: ~p"/users/log-in")}
        end

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply,
         socket
         |> assign_form(changeset)
         |> assign(:admission_error, nil)
         |> push_event("reset-turnstile", %{})}

      {:error, reason} ->
        {:noreply,
         socket
         |> assign(:admission_error, Admission.message(reason))
         |> push_event("reset-turnstile", %{})}
    end
  end

  def handle_event("account_validate", %{"user" => params}, socket) do
    changeset = Accounts.change_user_email(%User{}, params, validate_unique: false)
    {:noreply, assign_form(socket, %{changeset | action: :validate})}
  end

  defp assign_form(socket, changeset), do: assign(socket, :form, to_form(changeset, as: :user))
end
