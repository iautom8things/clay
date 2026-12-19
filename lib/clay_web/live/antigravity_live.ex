defmodule ClayWeb.AntigravityLive do
  use ClayWeb, :live_view
  alias Clay.Agent.Antigravity.Setup

  @impl Phoenix.LiveView
  def mount(_params, _session, socket) do
    if Setup.available?() do
      setup = Setup.cached_status()
      cli_available = not is_nil(Setup.cli())

      probe? =
        connected?(socket) and setup.state not in [:unavailable, :unsupported, :not_installed]

      socket =
        assign(socket,
          page_title: "Antigravity",
          setup: setup,
          cli_available: cli_available,
          probing: probe?,
          busy: nil,
          auth_url: nil,
          error: nil,
          key_form: to_form(%{"api_key" => ""}, as: :antigravity)
        )

      socket = if probe?, do: start_async(socket, :probe, &Setup.status/0), else: socket
      {:ok, socket}
    else
      {:ok, push_navigate(socket, to: ~p"/")}
    end
  end

  @impl Phoenix.LiveView
  def handle_event("install", _, socket), do: begin(socket, :install, &Setup.install/0)

  def handle_event("google", _, socket) do
    owner = self()

    begin(socket, :google, fn ->
      Setup.sign_in("oauth-personal", nil, fn
        %{"type" => "clay.auth_url", "url" => url} -> send(owner, {:auth_url, url})
        _ -> :ok
      end)
    end)
  end

  def handle_event("api_key", %{"antigravity" => %{"api_key" => key}}, socket) do
    socket = assign(socket, key_form: to_form(%{"api_key" => ""}, as: :antigravity))
    begin(socket, :api_key, fn -> Setup.sign_in("gemini-api-key", key) end)
  end

  def handle_event("use_cli", _, socket), do: begin(socket, :refresh, &Setup.use_cli/0)
  def handle_event("use_registry", _, socket), do: begin(socket, :refresh, &Setup.use_registry/0)
  def handle_event("refresh", _, socket), do: begin(socket, :refresh, &Setup.refresh/0)
  def handle_event("sign_out", _, socket), do: begin(socket, :sign_out, &Setup.sign_out/0)
  def handle_event("remove", _, socket), do: begin(socket, :remove, &Setup.remove/0)

  def handle_event("cancel", _, socket) do
    {:noreply,
     socket |> cancel_async(:setup) |> assign(busy: nil, auth_url: nil, error: "Setup cancelled.")}
  end

  defp begin(%{assigns: %{busy: nil}} = socket, operation, fun) do
    if Setup.available?() do
      {:noreply,
       socket |> assign(busy: operation, error: nil, auth_url: nil) |> start_async(:setup, fun)}
    else
      {:noreply, push_navigate(socket, to: ~p"/")}
    end
  end

  defp begin(socket, _operation, _fun), do: {:noreply, socket}

  @impl Phoenix.LiveView
  def handle_info({:auth_url, url}, socket), do: {:noreply, assign(socket, :auth_url, url)}

  @impl Phoenix.LiveView
  def handle_async(:probe, {:ok, status}, socket),
    do: {:noreply, assign(socket, setup: status, probing: false)}

  def handle_async(:probe, {:exit, _}, socket),
    do: {:noreply, assign(socket, probing: false)}

  def handle_async(:setup, {:ok, result}, socket) do
    error =
      case result do
        :ok -> nil
        {:error, message} when is_binary(message) -> message
        _ -> "Antigravity setup failed. Try again."
      end

    {:noreply, assign(socket, setup: Setup.status(), busy: nil, auth_url: nil, error: error)}
  end

  def handle_async(:setup, {:exit, _}, socket),
    do:
      {:noreply,
       assign(socket, busy: nil, auth_url: nil, error: "Antigravity setup stopped. Try again.")}

  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <div id="antigravity-settings" class="mx-auto max-w-2xl px-gutter py-8 flex flex-col gap-6">
        <.button
          id="antigravity-back"
          navigate={~p"/"}
          variant="plain"
          class="self-start"
          icon="hero-chevron-left"
        >
          Projects
        </.button>
        <header class="flex flex-col gap-2">
          <div class="flex flex-wrap items-center gap-2.5">
            <h1 class="text-large-title font-display">Antigravity</h1>
            <.badge tone={state_tone(@setup.state)}>{state_label(@setup.state)}</.badge>
          </div>
          <p class="text-body text-label-2">
            Google's official ACP agent. Available here in Clay Local's Mac development service.
          </p>
        </header>

        <.notice
          :if={@error}
          id="antigravity-error"
          tone="fail"
          icon="hero-exclamation-circle-mini"
        >
          {@error}
        </.notice>

        <p
          :if={@probing && is_nil(@busy)}
          id="antigravity-probing"
          role="status"
          class="text-footnote text-label-2"
        >
          Checking Antigravity runtime…
        </p>

        <.card :if={@busy} id="antigravity-progress" variant="on_canvas" role="status">
          <div class="flex flex-col gap-3">
            <div class="flex items-center gap-3">
              <.ring size="md" label={progress(@busy)} />
              <p class="text-body">{progress(@busy)}</p>
            </div>
            <div :if={@auth_url} class="flex flex-col gap-2 pt-1">
              <.button
                id="antigravity-auth-link"
                href={@auth_url}
                target="_blank"
                rel="noopener noreferrer"
                variant="filled"
                icon="hero-arrow-top-right-on-square"
                class="self-start"
              >
                Continue with Google
              </.button>
              <p class="text-footnote text-label-2">
                Clay will confirm sign-in after Antigravity opens a session.
              </p>
            </div>
            <div class="flex justify-end">
              <.button id="antigravity-cancel" phx-click="cancel" variant="gray" size="sm">
                Cancel
              </.button>
            </div>
          </div>
        </.card>

        <.group
          :if={@setup.runtime == "cli" || (@cli_available && @setup.runtime == "registry")}
          header="Runtime"
        >
          <div
            :if={@setup.runtime == "cli"}
            id="antigravity-cli-source"
            class="px-4 py-3.5 flex flex-col sm:flex-row sm:items-center gap-3"
          >
            <div class="flex items-start gap-3 min-w-0 flex-1">
              <span class="k-row-icon mt-0.5" data-tone="tint">
                <.glyph name="hero-command-line" class="size-4.5" />
              </span>
              <div class="k-row-main">
                <div class="k-row-title font-medium">Using agy acp</div>
                <div class="k-row-sub">
                  Uses agy acp and agy's saved Google sign-in. Clay excludes default MCP servers, hooks, rules and skills.
                </div>
              </div>
            </div>
            <.button
              id="antigravity-use-registry"
              phx-click="use_registry"
              disabled={not is_nil(@busy)}
              variant="gray"
              size="sm"
              class="self-start sm:self-center shrink-0"
            >
              Use a separate Antigravity profile
            </.button>
          </div>
          <div
            :if={@cli_available && @setup.runtime == "registry"}
            id="antigravity-registry-source"
            class="px-4 py-3.5 flex flex-col sm:flex-row sm:items-center gap-3"
          >
            <div class="flex items-start gap-3 min-w-0 flex-1">
              <span class="k-row-icon mt-0.5" data-tone="neutral">
                <.glyph name="hero-cube-transparent" class="size-4.5" />
              </span>
              <div class="k-row-main">
                <div class="k-row-title font-medium">Separate Antigravity profile</div>
                <div class="k-row-sub">
                  Uses Clay's pinned Antigravity runtime under ~/.clay/antigravity.
                </div>
              </div>
            </div>
            <.button
              id="antigravity-use-cli"
              phx-click="use_cli"
              disabled={not is_nil(@busy)}
              variant="gray"
              size="sm"
              class="self-start sm:self-center shrink-0"
            >
              Use agy's saved sign-in
            </.button>
          </div>
        </.group>

        <%= case {@setup.state, @setup.runtime} do %>
          <% {:unsupported, _} -> %>
            <.notice id="antigravity-unsupported" tone="warn" icon="hero-exclamation-triangle-mini">
              Antigravity setup supports macOS on Apple silicon. Intel, Linux and Windows are not supported here.
            </.notice>
          <% {:broken, "cli"} -> %>
            <.notice id="antigravity-cli-broken" tone="fail" icon="hero-exclamation-circle-mini">
              agy acp could not start. Check agy in a terminal, then reload this page.
            </.notice>
          <% {state, _} when state in [:not_installed, :broken] -> %>
            <.card variant="on_canvas" title="Install Antigravity">
              <div class="flex flex-col gap-4">
                <p id="antigravity-not-installed" class="text-body text-label-2">
                  {if state == :broken,
                    do: "Antigravity could not start. Install it again to repair the runtime.",
                    else: "Install the official agent to choose a sign-in method."}
                </p>
                <.button
                  id="antigravity-install"
                  phx-click="install"
                  disabled={not is_nil(@busy)}
                  variant="filled"
                  size="lg"
                  block
                  icon="hero-arrow-down-tray"
                >
                  Install Antigravity (98 MB)
                </.button>
                <p class="text-footnote text-label-2">
                  Version {Setup.version()}. Clay checks the registry checksum before installation. Updates are manual.
                </p>
              </div>
            </.card>
          <% {:signed_out, _} -> %>
            <div id="antigravity-signed-out" class="flex flex-col gap-5">
              <.card variant="on_canvas" title="Sign in with Google">
                <div class="flex flex-col gap-3">
                  <p id="antigravity-google-terms" class="text-subhead text-label-2">
                    Sign in with Google. Uses your Google AI plan. Google's FAQ says third-party tools with an Antigravity login can get an account suspended. T3 Code's reading is that the official agent is fine for one person. You decide.
                  </p>
                  <div class="flex flex-wrap items-center gap-3 pt-1">
                    <.button
                      id="antigravity-google"
                      phx-click={if @setup.runtime == "cli", do: "use_cli", else: "google"}
                      disabled={not is_nil(@busy)}
                      variant="filled"
                    >
                      {if @setup.runtime == "cli",
                        do: "Check agy's sign-in",
                        else: "Sign in with Google"}
                    </.button>
                    <.button
                      id="antigravity-faq"
                      href="https://antigravity.google/docs/faq/"
                      target="_blank"
                      rel="noopener noreferrer"
                      variant="gray"
                    >
                      Read Google's FAQ
                    </.button>
                  </div>
                  <p
                    :if={@setup.runtime == "cli"}
                    id="antigravity-cli-sign-in-help"
                    class="text-footnote text-label-2"
                  >
                    To sign in, run agy in Terminal. Then check again here.
                  </p>
                </div>
              </.card>

              <.card
                :if={@setup.runtime == "registry"}
                variant="on_canvas"
                title="Or use a Gemini API key"
              >
                <.form
                  for={@key_form}
                  id="antigravity-key-form"
                  phx-submit="api_key"
                  class="flex flex-col gap-3"
                >
                  <p class="text-subhead text-label-2">
                    Use a Gemini API key. Google's recommended route. You pay per token.
                  </p>
                  <.text_field
                    field={@key_form[:api_key]}
                    id="antigravity-api-key"
                    label="Gemini API key"
                    type="password"
                    autocomplete="new-password"
                  />
                  <.button
                    id="antigravity-key-save"
                    type="submit"
                    disabled={not is_nil(@busy)}
                    variant="gray"
                    class="self-start"
                  >
                    Use API key
                  </.button>
                </.form>
              </.card>
            </div>
          <% {:ready, _} -> %>
            <div id="antigravity-ready" class="flex flex-col gap-5">
              <.group header="Connection">
                <div
                  id="antigravity-method"
                  class="px-4 py-3.5 flex flex-col sm:flex-row sm:items-center gap-3"
                >
                  <div class="flex items-start gap-3 min-w-0 flex-1">
                    <span class="k-row-icon mt-0.5" data-tone="pass">
                      <.glyph name="hero-check-circle" class="size-4.5" />
                    </span>
                    <div class="k-row-main">
                      <div class="k-row-title font-medium">Ready</div>
                      <div class="k-row-sub">
                        {if @setup.method == "gemini-api-key",
                          do: "Gemini API key. You pay per token.",
                          else: "Google sign-in. On your Google plan."}
                      </div>
                    </div>
                  </div>
                  <.button
                    id="antigravity-refresh"
                    phx-click="refresh"
                    disabled={not is_nil(@busy)}
                    variant="gray"
                    size="sm"
                    icon="hero-arrow-path-mini"
                    class="self-start sm:self-center shrink-0"
                  >
                    Refresh models
                  </.button>
                </div>
              </.group>

              <.group
                header="Available models from your last session"
                footer="Reported directly by your Antigravity session, including any partner models enabled on your account."
              >
                <div id="antigravity-models">
                  <.list_row
                    :for={model <- @setup.models}
                    id={"antigravity-model-#{model.id}"}
                    title={model.label}
                    subtitle={model.id}
                  >
                    <:trailing>
                      <.badge tone={model_family_tone(model.id)}>
                        {model_family_label(model.id)}
                      </.badge>
                    </:trailing>
                  </.list_row>
                </div>
              </.group>

              <.group header="Account">
                <.list_row
                  id="antigravity-sign-out"
                  icon="hero-arrow-right-on-rectangle"
                  title={
                    if @setup.runtime == "cli",
                      do: "Disconnect from Clay",
                      else: "Sign out"
                  }
                  subtitle="Stops running Antigravity turns and clears saved sessions."
                  popovertarget="antigravity-sign-out-sheet"
                  disabled={not is_nil(@busy)}
                  destructive
                />
                <.list_row
                  id="antigravity-remove"
                  icon="hero-trash"
                  title={
                    if @setup.runtime == "cli",
                      do: "Remove Clay profile",
                      else: "Remove Antigravity"
                  }
                  subtitle="Deletes Clay's local Antigravity profile and cached sessions."
                  popovertarget="antigravity-remove-sheet"
                  disabled={not is_nil(@busy)}
                  destructive
                />
              </.group>

              <.action_sheet
                id="antigravity-sign-out-sheet"
                title={
                  if @setup.runtime == "cli",
                    do: "Disconnect Antigravity?",
                    else: "Sign out of Antigravity?"
                }
                message="This stops running Antigravity turns and clears their saved sessions."
                confirm_label={if @setup.runtime == "cli", do: "Disconnect", else: "Sign out"}
                on_confirm="sign_out"
              />
            </div>
        <% end %>

        <.group :if={@setup.state in [:signed_out, :broken]} header="Cleanup">
          <.list_row
            id="antigravity-remove"
            icon="hero-trash"
            title={
              if @setup.runtime == "cli",
                do: "Remove Clay profile",
                else: "Remove Antigravity"
            }
            subtitle="Deletes Clay's local Antigravity profile and cached sessions."
            popovertarget="antigravity-remove-sheet"
            disabled={not is_nil(@busy)}
            destructive
          />
        </.group>

        <.action_sheet
          :if={@setup.state in [:signed_out, :ready, :broken]}
          id="antigravity-remove-sheet"
          title={
            if @setup.runtime == "cli",
              do: "Remove Clay's Antigravity profile?",
              else: "Remove Antigravity?"
          }
          message="This stops running Antigravity turns and clears their saved sessions."
          confirm_label="Remove"
          on_confirm="remove"
        />
      </div>
    </Layouts.app>
    """
  end

  defp state_tone(:ready), do: "pass"
  defp state_tone(:signed_out), do: "warn"
  defp state_tone(:broken), do: "fail"
  defp state_tone(_), do: "neutral"

  defp state_label(:ready), do: "Ready"
  defp state_label(:signed_out), do: "Signed out"
  defp state_label(:broken), do: "Needs repair"
  defp state_label(:unsupported), do: "Unsupported"
  defp state_label(_), do: "Not installed"

  defp progress(:install),
    do: "Downloading, checking the checksum and starting the official agent…"

  defp progress(:google), do: "Waiting for Google sign-in…"
  defp progress(:api_key), do: "Checking the API key by opening a session…"
  defp progress(:refresh), do: "Opening a session to refresh available models…"
  defp progress(:sign_out), do: "Signing out…"
  defp progress(:remove), do: "Removing Antigravity…"

  defp model_family_label(id) when is_binary(id) do
    down = String.downcase(id)

    cond do
      String.contains?(down, "orchestrator") -> "Orchestrator"
      String.starts_with?(down, "gemini") -> "Gemini"
      String.starts_with?(down, "claude") -> "Partner · Claude"
      true -> "Session"
    end
  end

  defp model_family_label(_), do: "Session"

  defp model_family_tone(id) when is_binary(id) do
    down = String.downcase(id)

    if String.starts_with?(down, "gemini") and not String.contains?(down, "orchestrator"),
      do: "tint",
      else: "neutral"
  end

  defp model_family_tone(_), do: "neutral"
end
