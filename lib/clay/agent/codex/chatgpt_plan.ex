defmodule Clay.Agent.Codex.ChatGPTPlan do
  @moduledoc """
  The `chatgpt_plan` payer driver for Clay Local: Codex sends the turn straight
  to the Responses API with the owner's Sign in with ChatGPT access token, as the
  open-source route documents
  (https://developers.openai.com/siwc/token-sharing-open-source/codex-app-server).
  There is no gateway and no Clay key to fall back to.
  """

  alias Clay.Agent.Codex.Hosted

  @token_env "CLAY_CHATGPT_ACCESS_TOKEN"
  # A port child inherits the server's environment; these never reach Codex.
  @withheld ~w(OPENAI_API_KEY CODEX_API_KEY SECRET_KEY_BASE RELEASE_COOKIE DATABASE_URL
               CLAY_SESSION_SIGNING_KEY)

  def prepare(project, access_token) when is_binary(access_token) do
    home = Hosted.home!(project)

    model =
      case Application.get_env(:clay, :chatgpt, [])[:model] do
        nil -> []
        model -> [{"model", model}]
      end

    settings =
      model ++
        [
          {"model_provider", "openai_chatgpt_plan"},
          {"model_providers.openai_chatgpt_plan",
           %{
             "name" => "ChatGPT plan",
             "base_url" => Clay.ChatGPT.OAuth.api_url(),
             "env_key" => @token_env,
             "wire_api" => "responses",
             "requires_openai_auth" => false,
             "supports_websockets" => false
           }},
          {"approval_policy", "never"},
          # Clay Local's container is the sandbox; Codex's bubblewrap cannot run inside it.
          {"sandbox_mode", "danger-full-access"},
          # Plan usage refuses multi-agent requests. Web search is on: OpenAI's
          # token-sharing preview serves it, subject to model and workspace policy.
          {"features.multi_agent", false},
          {"features.multi_agent_v2", false},
          {"agents.enabled", false},
          {"analytics.enabled", false}
        ]

    env =
      [{"CODEX_HOME", home}, {@token_env, access_token}] ++ Enum.map(@withheld, &{&1, false})

    # CODEX_HOME is in the project, which the agent can write: no config.toml or
    # exec rules a turn leaves there apply, and home!/1 removed its .env.
    {["--ignore-user-config", "--ignore-rules"] ++ Hosted.overrides(settings), env}
  end

  @doc "The plan token a turn's environment carries, for `Clay.ChatGPT.refused/1`."
  def token(env) do
    case List.keyfind(env, @token_env, 0) do
      {@token_env, token} when is_binary(token) -> token
      _ -> nil
    end
  end

  @doc """
  The actions for a turn that failed: plan errors in plain words, and
  `:plan_refused` when the Responses API refused the plan token, so
  `Clay.Agent` has the session renewed for the next turn.
  """
  def failure(message) when is_binary(message) do
    cond do
      message =~ "subscription_sharing_usage_limit_exceeded" ->
        [
          {:done,
           "Your ChatGPT plan's usage limit is reached. Check usage in ChatGPT settings, then try again."}
        ]

      message =~ "subscription_sharing_usage_unavailable" ->
        [{:done, "ChatGPT can't serve your plan's usage right now. Try again in a few minutes."}]

      message =~ "subscription_sharing_user_not_eligible" ->
        [{:done, "This ChatGPT account can't share its plan with Clay. Plus and Pro plans can."}]

      message =~ ~r/subscription_sharing_invalid_user|unexpected status 401\b/ ->
        [
          :plan_refused,
          {:done,
           "ChatGPT refused Clay's session. Send your message again, or sign in again " <>
             "if the Usage page says you're signed out."}
        ]

      true ->
        [{:done, message}]
    end
  end
end
