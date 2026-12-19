defmodule Clay.Agent.Catalog do
  @moduledoc "Models offered by the local CLIs and each project's next-turn choice."

  @efforts ~w(low medium high xhigh max ultra)
  @backends ~w(claude codex antigravity grok)
  @claude [
    {"claude-opus-5-5", "Opus 5.5", "medium"},
    {"claude-sonnet-5-5", "Sonnet 5.5", "medium"},
    {"claude-fable-5-2", "Fable 5.2", "high"},
    {"claude-fable-5-1", "Fable 5.1", "high"},
    {"claude-haiku-5-5", "Haiku 5.5", "medium"}
  ]
  @codex ~w(gpt-6.1-sol gpt-6.1-terra gpt-6-astra gpt-6-sol gpt-6-luna gpt-5.6-sol gpt-5.6-terra gpt-5.6-luna)

  def models("claude") do
    for {id, label, default} <- @claude,
        do: %{id: id, label: label, efforts: @efforts -- ["ultra"], default_effort: default}
  end

  def models("codex") do
    with {:ok, %{models: rows}} when is_list(rows) <- Clay.Agent.Codex.AppServer.get(),
         [_ | _] = models <- app_server_models(rows) do
      models
    else
      _ -> fallback_codex()
    end
  end

  def models("antigravity") do
    module = Clay.Agent.Antigravity

    if Code.ensure_loaded?(module) and function_exported?(module, :models, 0),
      do: apply(module, :models, []),
      else: []
  end

  def models("grok") do
    module = Clay.Agent.Grok

    if Code.ensure_loaded?(module) and function_exported?(module, :models, 0),
      do: apply(module, :models, []),
      else: []
  end

  def models(_backend), do: []

  @doc "Whether `model` appears in `backend`'s current offered catalog."
  def offered?(backend, model) when is_binary(model) do
    Enum.any?(models(backend), &(&1.id == model))
  end

  def offered?(_backend, _model), do: false

  @doc """
  The stored next-turn choice for `backend`.

  An explicit safely-formed model ID is never silently replaced with Default
  (`nil`), even if the current catalog list does not include it yet. Effort
  is preserved for Default (`model == nil`) as well as for explicit models.
  """
  def choice(project, backend \\ nil) do
    backend = backend || project.agent_backend
    stored = normalize(Map.get(project, :agent_settings))[backend] || %{}
    model = stored["model"]
    effort = stored["effort"]
    rows = models(backend)

    case {model, rows} do
      {nil, _} ->
        if is_nil(effort) do
          %{model: nil, effort: nil}
        else
          allowed = default_efforts(project, backend)
          %{model: nil, effort: if(effort in allowed, do: effort)}
        end

      {_, []} ->
        %{model: model, effort: effort}

      {_, rows} ->
        case Enum.find(rows, &(&1.id == model)) do
          nil ->
            # Never silently fall back an explicit model to Default.
            allowed = backend_efforts(backend, rows)
            %{model: model, effort: if(effort in allowed, do: effort)}

          row ->
            %{model: model, effort: if(effort in row.efforts, do: effort)}
        end
    end
  end

  @doc "Effort levels selectable for `model` (or Default when `model` is nil) on `backend`."
  def efforts_for(project, backend, nil), do: default_efforts(project, backend)

  def efforts_for(_project, backend, model) when is_binary(model) do
    rows = models(backend)

    case Enum.find(rows, &(&1.id == model)) do
      %{efforts: efforts} -> efforts
      nil -> backend_efforts(backend, rows)
    end
  end

  @doc "Effort levels selectable when Model is Default on `backend`."
  def default_efforts(project \\ nil, backend) do
    rows = models(backend)

    effective_model =
      case backend do
        "codex" -> codex_defaults().model
        "claude" -> (project && ran_default(project)) || claude_model(env_model() || "default")
        _ -> nil
      end

    row =
      (effective_model && Enum.find(rows, &(&1.id == effective_model))) ||
        Enum.find(rows, &Map.get(&1, :provider_default, false)) ||
        List.first(rows)

    case row do
      %{efforts: [_ | _] = efforts} -> efforts
      _ -> backend_efforts(backend, rows)
    end
  end

  defp backend_efforts("claude", _rows), do: @efforts -- ["ultra"]
  defp backend_efforts("codex", _rows), do: @efforts
  defp backend_efforts("grok", []), do: ~w(low medium high xhigh)
  defp backend_efforts("antigravity", []), do: ~w(low medium high xhigh)

  defp backend_efforts(_backend, rows) do
    union = rows |> Enum.flat_map(& &1.efforts) |> Enum.uniq()
    Enum.filter(@efforts, &(&1 in union))
  end

  @doc "Explicit CLI flags, including eval overrides. Hosted ignores project choices."
  def command_choice(project, backend) do
    chosen =
      if Clay.Hosted.enabled?(), do: %{model: nil, effort: nil}, else: choice(project, backend)

    case backend do
      "claude" ->
        case Application.get_env(:clay, :claude_model) do
          nil -> chosen
          model -> %{model: model, effort: nil}
        end

      "codex" ->
        config = Application.get_env(:clay, :codex_config, %{})

        %{
          model: Map.get(config, "model", chosen.model),
          effort: Map.get(config, "model_reasoning_effort", chosen.effort)
        }

      _ ->
        chosen
    end
  end

  @doc "The model and effort that a turn's flags and local CLI configuration select."
  def effective_choice(project, backend, session \\ nil) do
    chosen = command_choice(project, backend)

    cond do
      Clay.Hosted.enabled?() ->
        chosen

      backend == "codex" ->
        defaults = codex_defaults()
        %{model: chosen.model || defaults.model, effort: chosen.effort || defaults.effort}

      backend == "claude" ->
        # Claude's Default names the model init reported on the project's last
        # Default turn, then ANTHROPIC_MODEL / the CLI alias, never settings.json.
        configured =
          if session,
            do: "default",
            else: env_model() || "default"

        model =
          chosen.model || if(configured == "default", do: ran_default(project)) ||
            claude_model(configured)

        row = Enum.find(models("claude"), &(&1.id == model))
        base_effort = chosen.effort || (row && row.default_effort)

        effort =
          cond do
            not is_nil(chosen.effort) ->
              chosen.effort

            env = System.get_env("CLAUDE_CODE_EFFORT_LEVEL") ->
              if env in ~w(low medium high xhigh max), do: env, else: nil

            true ->
              base_effort
          end

        %{model: model, effort: effort}

      backend in ~w(antigravity grok) ->
        rows = models(backend)

        row =
          if chosen.model,
            do: Enum.find(rows, &(&1.id == chosen.model)),
            else: Enum.find(rows, &Map.get(&1, :provider_default, false)) || List.first(rows)

        %{
          model: chosen.model || (row && row.id),
          effort: chosen.effort || (row && row.default_effort)
        }

      true ->
        chosen
    end
  end

  def default_label(project, backend \\ nil) do
    backend = backend || project.agent_backend

    choice =
      effective_choice(%{project | agent_settings: %{}}, backend, project.agent_sessions[backend])

    provider_default =
      if backend == "codex" and not codex_defaults().profile?,
        do: Enum.find(models(backend), &Map.get(&1, :provider_default, false))

    choice =
      if is_nil(choice.model) and provider_default,
        do: %{
          model: provider_default.id,
          effort: choice.effort || provider_default.default_effort
        },
        else: choice

    if choice.model do
      detail =
        label(backend, choice.model, choice.effort)
        |> String.split(" · ", parts: 2)
        |> List.last()

      "Default (#{detail})"
    else
      "Default"
    end
  end

  defp codex_defaults do
    home = System.get_env("CODEX_HOME") || Path.expand("~/.codex")

    text =
      case File.read(Path.join(home, "config.toml")) do
        {:ok, text} ->
          if String.valid?(text),
            do: text |> String.split(~r/^\s*\[/m, parts: 2) |> hd(),
            else: ""

        _ ->
          ""
      end

    profile? = text =~ ~r/^\s*(?:profile|"profile"|'profile')\s*=/m

    # Read only flat scalar keys. A selected profile needs a full TOML resolver;
    # leave it unknown rather than price the root model instead of that profile.
    values =
      if profile? do
        %{}
      else
        Enum.reduce(String.split(text, "\n"), %{}, fn line, values ->
          case Regex.named_captures(
                 ~r/\A\s*(?<key>model|model_reasoning_effort)\s*=\s*(?:"(?<double>[^"\\]*)"|'(?<single>[^']*)')\s*(?:#.*)?\z/,
                 line
               ) do
            nil ->
              values

            capture ->
              value = Enum.find([capture["double"], capture["single"]], &(&1 not in [nil, ""]))

              Map.put(
                values,
                capture["key"],
                if(Map.has_key?(values, capture["key"]), do: nil, else: value)
              )
          end
        end)
      end

    %{
      model: if(safe_id?(values["model"]), do: values["model"]),
      profile?: profile?,
      effort:
        if(values["model_reasoning_effort"] in @efforts, do: values["model_reasoning_effort"])
    }
  end

  @doc "The model ANTHROPIC_MODEL names for a new Claude conversation, or nil."
  def env_model do
    case System.get_env("ANTHROPIC_MODEL") do
      model when model in [nil, ""] -> nil
      model -> model
    end
  end

  # Usage rows mark a turn that ran the CLI's default (Clay.Agent.Usage).
  defp ran_default(project) do
    (Map.get(project, :agent_usage) || [])
    |> Enum.reverse()
    |> Enum.find_value(fn
      %{"backend" => "claude", "default" => true, "model" => model} when is_binary(model) ->
        claude_model(model)

      _ ->
        nil
    end)
  end

  defp claude_model("default") do
    case System.get_env("ANTHROPIC_DEFAULT_MODEL") do
      value when value in [nil, "default"] -> "claude-opus-5-5"
      value -> claude_model(value)
    end
  end

  defp claude_model(model) when model in ~w(opus sonnet fable haiku) do
    %{
      "opus" => "claude-opus-5-5",
      "sonnet" => "claude-sonnet-5-5",
      "fable" => "claude-fable-5-2",
      "haiku" => "claude-haiku-5-5"
    }[model]
  end

  defp claude_model(model), do: if(safe_id?(model), do: model)

  @doc "Validate a person's choice against the models currently offered. Empty strings clear it."
  def validate(backend, model, effort) do
    model = if model == "", do: nil, else: model
    effort = if effort == "", do: nil, else: effort
    rows = models(backend)
    row = Enum.find(rows, &(&1.id == model))

    cond do
      is_nil(model) and is_nil(effort) ->
        {:ok, %{}}

      is_nil(model) and is_binary(effort) ->
        if effort in default_efforts(nil, backend),
          do: {:ok, %{"effort" => effort}},
          else: {:error, "Choose an effort this model supports."}

      is_nil(model) ->
        {:error, "Choose an effort this model supports."}

      is_nil(row) ->
        {:error, "Choose a model from the list."}

      not is_nil(effort) and effort not in row.efforts ->
        {:error, "Choose an effort this model supports."}

      true ->
        {:ok, Map.reject(%{"model" => model, "effort" => effort}, fn {_, v} -> is_nil(v) end)}
    end
  end

  @doc "Drop malformed stored settings without consulting a CLI's changing model list."
  def normalize(settings) when is_map(settings) do
    for {backend, %{} = values} <- settings,
        backend in @backends,
        normalized = normalize_entry(values),
        map_size(normalized) > 0,
        into: %{} do
      {backend, normalized}
    end
  end

  def normalize(_settings), do: %{}

  defp normalize_entry(values) do
    model = if safe_id?(values["model"]), do: values["model"]
    effort = if values["effort"] in @efforts, do: values["effort"]

    %{}
    |> then(&if(model, do: Map.put(&1, "model", model), else: &1))
    |> then(&if(effort, do: Map.put(&1, "effort", effort), else: &1))
  end

  def label(backend, model, effort) do
    name = model_label(backend, model)

    [String.capitalize(backend), name, effort && effort_label(effort)]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
  end

  @doc "A readable short name for `model` on `backend`."
  def model_label(_backend, nil), do: "Default"

  def model_label(backend, model) when is_binary(model) do
    case Enum.find(models(backend), &(&1.id == model)) do
      %{label: label} -> label
      nil -> humanize_model(model)
    end
  end

  defp effort_label("xhigh"), do: "Xhigh"
  defp effort_label(effort) when is_binary(effort), do: String.capitalize(effort)

  @doc false
  def humanize_model(nil), do: nil

  def humanize_model(id) when is_binary(id) do
    clean = Regex.replace(~r/(?:-\d{8})?(?:\[\w+\])?\z/, id, "")

    cond do
      String.starts_with?(clean, "claude-") ->
        case String.split(String.trim_leading(clean, "claude-"), "-", trim: true) do
          [family, major] ->
            if digits?(major),
              do: "#{String.capitalize(family)} #{major}",
              else: Enum.map_join([family, major], " ", &String.capitalize/1)

          [family, major, minor | rest] ->
            if digits?(major) and digits?(minor) do
              tail = Enum.map(rest, &String.capitalize/1)
              Enum.join([String.capitalize(family), "#{major}.#{minor}" | tail], " ")
            else
              Enum.map_join([family, major, minor | rest], " ", &String.capitalize/1)
            end

          parts ->
            Enum.map_join(parts, " ", &String.capitalize/1)
        end

      String.starts_with?(clean, "gemini-") ->
        clean
        |> String.split("-", trim: true)
        |> Enum.reject(&(&1 == "preview"))
        |> Enum.map_join(" ", &capitalize_token/1)

      String.starts_with?(clean, "gpt-") ->
        case String.split(clean, "-", trim: true) do
          ["gpt", version | rest] ->
            Enum.join(["GPT-#{version}" | Enum.map(rest, &capitalize_token/1)], " ")

          _ ->
            clean
        end

      String.starts_with?(clean, "grok-") ->
        clean
        |> String.split("-", trim: true)
        |> Enum.map_join(" ", &capitalize_token/1)

      true ->
        id
    end
  end

  defp capitalize_token(token) do
    if token =~ ~r/^\d/, do: token, else: String.capitalize(token)
  end

  defp digits?(str), do: str =~ ~r/^\d+$/

  defp app_server_models(rows) do
    rows
    |> Enum.filter(&is_map/1)
    |> Enum.flat_map(fn row ->
      levels =
        if is_list(row["supportedReasoningEfforts"]),
          do: row["supportedReasoningEfforts"],
          else: []

      efforts = for %{"reasoningEffort" => effort} <- levels, effort in @efforts, do: effort

      if row["hidden"] != true and safe_id?(row["model"]) and
           is_binary(row["displayName"]) and efforts != [] do
        [
          %{
            id: row["model"],
            label: String.replace(row["displayName"], ~r/\A(GPT-[0-9.]+)-/, "\\1 "),
            efforts: Enum.uniq(efforts),
            default_effort:
              if(row["defaultReasoningEffort"] in efforts, do: row["defaultReasoningEffort"]),
            provider_default: row["isDefault"] == true
          }
        ]
      else
        []
      end
    end)
    |> Enum.uniq_by(& &1.id)
  end

  defp fallback_codex do
    for id <- @codex do
      [_, version, name] = String.split(id, "-")

      %{
        id: id,
        label: "GPT-#{version} #{String.capitalize(name)}",
        efforts: if(name == "luna", do: @efforts -- ["ultra"], else: @efforts),
        default_effort: if(id == "gpt-6.1-terra", do: "low", else: "medium")
      }
    end
  end

  defp safe_id?(id), do: is_binary(id) and id =~ ~r/\A[A-Za-z0-9][A-Za-z0-9_.:-]{0,127}\z/
end
