defmodule Clay.Gateway.Request do
  @moduledoc "Rebuilds stateless Responses requests from the registered worker shape."

  alias Clay.Gateway.{Shapes, Tokens}

  @fields ~w(instructions input tools tool_choice parallel_tool_calls reasoning max_output_tokens prompt_cache_key include text)
  @accepted_fields @fields ++ ~w(model stream store background safety_identifier client_metadata)
  @content_types ~w(input_text output_text)

  # A worker request over this is told its context is full, so its thread
  # compacts before the body cap even when the last round trip added 2 MiB.
  @compact_bytes Clay.Gateway.Body.max_bytes() - 2 * 1_048_576

  @doc """
  Validates `body` against the session's registered shape and rebuilds it, and
  counts its input bound (`Clay.Gateway.Tokens.count/1`). `bytes` is the body's
  size.

  When the shape registers Codex's compaction request, a worker request that
  lists its tools and is over the bound, or over 6 MiB, gets
  `:context_length_exceeded` instead: Codex 0.160 then records its thread as
  full and compacts it before its next request. A compaction request keeps the
  bound and the body cap.
  """
  def rewrite(body, session, bytes) when is_map(body) do
    with {:ok, shape} <- Shapes.fetch(session["image_digest"]),
         :ok <- validate(body, shape),
         {:ok, model} <- model(session),
         {:ok, text} <- registered_text(body["text"], shape),
         rewritten <-
           body
           |> Map.take(@fields)
           |> Map.merge(%{
             "model" => model,
             "stream" => true,
             "store" => false,
             "background" => false,
             "safety_identifier" => safety_identifier(session["tenant_id"]),
             "max_output_tokens" => min(Map.get(body, "max_output_tokens", 32_000), 32_000),
             "reasoning" => reasoning(body["reasoning"])
           })
           |> put_text(text),
         {:ok, tokens} <-
           count(rewritten, bytes, Map.has_key?(shape, "compaction_input_prefix_sha256")) do
      {:ok, rewritten,
       %{input_tokens: tokens, credits: Tokens.credits(tokens, rewritten["max_output_tokens"])}}
    end
  end

  def rewrite(_, _, _), do: {:error, :invalid_request}

  defp count(body, bytes, compacts?) do
    result = Tokens.count(body)

    full? = match?({:error, :context_limit}, result) or bytes > @compact_bytes

    if full? and compacts? and lists_tools?(body),
      do: {:error, :context_length_exceeded},
      else: result
  end

  defp lists_tools?(%{"input" => [%{"type" => "additional_tools", "tools" => [_ | _]} | _]}),
    do: true

  defp lists_tools?(_), do: false

  defp validate(body, shape) do
    cond do
      not Enum.all?(Map.keys(body), &(&1 in @accepted_fields)) ->
        {:error, :unknown_request_field}

      not supported_text?(body) ->
        {:error, :unsupported_text}

      body["stream"] != true ->
        {:error, :stream_required}

      Map.get(body, "store", false) != false ->
        {:error, :store_forbidden}

      Map.get(body, "background", false) != false ->
        {:error, :background_forbidden}

      not is_integer(Map.get(body, "max_output_tokens", 32_000)) or
          Map.get(body, "max_output_tokens", 32_000) <= 0 ->
        {:error, :invalid_output_limit}

      not include?(body["include"]) ->
        {:error, :include_forbidden}

      not optional_fields?(body) ->
        {:error, :invalid_request}

      not reasoning?(body["reasoning"]) ->
        {:error, :reasoning_forbidden}

      true ->
        validate_shape(body, shape)
    end
  end

  # Codex leads with its tools and base instructions. Clay's developer message
  # follows them until Codex compacts the thread, and after the kept history from
  # then on. The developer items, wherever they are, must be the registered ones
  # in order.
  defp validate_shape(body, %{"request_format" => "codex_input"} = shape) do
    with false <- Map.has_key?(body, "instructions") or Map.has_key?(body, "tools"),
         [%{"type" => "additional_tools", "role" => "developer", "tools" => tools} | _] = input <-
           body["input"],
         true <- Enum.all?(input, &(is_map(&1) and valid_id?(&1))),
         true <- is_list(tools) and Enum.all?(tools, &namespace?/1),
         {developer, history} <- Enum.split_with(input, &(&1["role"] == "developer")),
         true <- Enum.take(input, 2) == Enum.take(developer, 2),
         true <- Enum.all?(developer, &privileged_item?/1),
         {:ok, namespaces} <- registered(tools, Shapes.input_hash(developer), shape),
         true <- Enum.all?(history, &native_item?(&1, namespaces)),
         true <- tool_choice?(body["tool_choice"], []) do
      :ok
    else
      _ -> {:error, :input_forbidden}
    end
  end

  defp validate_shape(body, shape) do
    cond do
      not is_binary(body["instructions"]) or
          not String.starts_with?(body["instructions"], shape["instruction_prefix"]) ->
        {:error, :instruction_prefix}

      not is_list(body["tools"]) or not Enum.all?(body["tools"], &tool?/1) ->
        {:error, :tool_forbidden}

      Shapes.hash(body["tools"]) != shape["tools_sha256"] ->
        {:error, :schema_hash}

      not input?(body["input"]) ->
        {:error, :input_forbidden}

      not tool_choice?(body["tool_choice"], body["tools"]) ->
        {:error, :tool_choice_forbidden}

      true ->
        :ok
    end
  end

  defp namespace?(%{"type" => "namespace", "name" => name, "tools" => tools}) do
    is_binary(name) and name != "" and is_list(tools) and Enum.all?(tools, &tool?/1)
  end

  defp namespace?(_), do: false

  defp valid_id?(item), do: not Map.has_key?(item, "id") or is_binary(item["id"])

  defp privileged_item?(%{"type" => "additional_tools", "role" => "developer"} = item),
    do: fields?(item, ~w(type role tools id))

  defp privileged_item?(
         %{"type" => "message", "role" => "developer", "content" => content} = item
       ),
       do: fields?(item, ~w(type role content id)) and content?(content)

  defp privileged_item?(_), do: false

  # Codex's compaction request offers no tools, so the calls in its history name
  # nothing the model can call.
  defp registered([], prefix, %{"compaction_input_prefix_sha256" => prefix}), do: {:ok, :any}

  defp registered(tools, prefix, %{"input_prefix_sha256" => prefix} = shape) do
    if Shapes.hash(tools) == shape["tools_sha256"],
      do: {:ok, Enum.map(tools, & &1["name"])},
      else: :error
  end

  defp registered(_tools, _prefix, _shape), do: :error

  defp native_item?(%{"type" => type, "namespace" => namespace} = item, namespaces)
       when type in ~w(function_call custom_tool_call),
       do:
         is_binary(namespace) and (namespaces == :any or namespace in namespaces) and
           item?(Map.delete(item, "namespace"))

  defp native_item?(item, _namespaces), do: item?(item)

  defp model(%{"model" => "gpt-6.1-sol"}), do: {:ok, "gpt-6.1-sol"}
  defp model(_), do: {:error, :model_unavailable}

  defp supported_text?(text) when is_binary(text),
    do: String.valid?(text) and not String.contains?(text, <<0>>)

  defp supported_text?(map) when is_map(map),
    do: Enum.all?(map, fn {key, value} -> supported_text?(key) and supported_text?(value) end)

  defp supported_text?(list) when is_list(list), do: Enum.all?(list, &supported_text?/1)
  defp supported_text?(_), do: true

  defp tool?(%{"type" => type, "name" => name}) when type in ~w(function custom),
    do: is_binary(name) and name != ""

  defp tool?(_), do: false

  defp input?(items) when is_list(items), do: Enum.all?(items, &item?/1)
  defp input?(_), do: false

  defp item?(%{"role" => role, "content" => content} = item)
       when role in ~w(user assistant) do
    Map.get(item, "type", "message") == "message" and
      fields?(item, ~w(type role content status id)) and content?(content)
  end

  defp item?(
         %{"type" => "function_call", "call_id" => call, "name" => name, "arguments" => arguments} =
           item
       ),
       do:
         fields?(item, ~w(type id call_id name arguments status)) and
           Enum.all?([call, name, arguments], &is_binary/1)

  defp item?(
         %{"type" => "custom_tool_call", "call_id" => call, "name" => name, "input" => input} =
           item
       ),
       do:
         fields?(item, ~w(type id call_id name input status)) and
           Enum.all?([call, name, input], &is_binary/1)

  defp item?(%{"type" => type, "call_id" => call, "output" => output} = item)
       when type in ~w(function_call_output custom_tool_call_output),
       do:
         fields?(item, ~w(type id call_id output status)) and is_binary(call) and content?(output)

  defp item?(%{"type" => "reasoning"} = item),
    do:
      fields?(item, ~w(type id summary content encrypted_content status)) and
        reasoning_parts?(Map.get(item, "summary", []), "summary_text") and
        reasoning_parts?(Map.get(item, "content", []), "reasoning_text") and
        (is_nil(item["encrypted_content"]) or is_binary(item["encrypted_content"]))

  defp item?(_), do: false

  defp fields?(item, keys),
    do:
      Enum.all?(Map.keys(item), &(&1 in keys)) and
        valid_id?(item) and
        (not Map.has_key?(item, "status") or
           item["status"] in ~w(in_progress completed incomplete))

  defp reasoning_parts?(parts, type) when is_list(parts),
    do:
      Enum.all?(parts, fn
        %{"type" => ^type, "text" => text} = part -> is_binary(text) and map_size(part) == 2
        _ -> false
      end)

  defp reasoning_parts?(_, _), do: false

  defp content?(text) when is_binary(text), do: true
  defp content?(parts) when is_list(parts), do: Enum.all?(parts, &part?/1)
  defp content?(_), do: false

  defp part?(%{"type" => "input_image", "image_url" => url} = part) do
    Enum.all?(Map.keys(part), &(&1 in ~w(type image_url detail))) and
      Map.get(part, "detail", "auto") in ~w(auto low high) and inline_image?(url)
  end

  defp part?(%{"type" => type, "text" => text} = part) when type in @content_types do
    is_binary(text) and Enum.all?(Map.keys(part), &(&1 in ~w(type text annotations))) and
      Map.get(part, "annotations", []) == []
  end

  defp part?(_), do: false

  defp inline_image?(url) when is_binary(url) do
    with [_, encoded] <- Regex.run(~r/\Adata:image\/(?:png|jpeg|webp);base64,(.*)\z/s, url),
         {:ok, bytes} <- Base.decode64(encoded),
         true <- byte_size(bytes) in 1..25_000_000,
         true <- Clay.Gateway.Image.valid?(bytes) do
      true
    else
      _ -> false
    end
  end

  defp inline_image?(_), do: false

  defp include?(nil), do: true

  defp include?(list) when is_list(list),
    do: Enum.all?(list, &(&1 == "reasoning.encrypted_content"))

  defp include?(_), do: false
  defp tool_choice?(choice, _tools) when choice in [nil, "auto", "none", "required"], do: true

  defp tool_choice?(%{"type" => type, "name" => name} = choice, tools)
       when type in ~w(function custom),
       do:
         is_binary(name) and map_size(choice) == 2 and
           Enum.any?(tools, &(&1["type"] == type and &1["name"] == name))

  defp tool_choice?(_, _), do: false

  defp optional_fields?(body) do
    (is_nil(body["parallel_tool_calls"]) or is_boolean(body["parallel_tool_calls"])) and
      (is_nil(body["prompt_cache_key"]) or is_binary(body["prompt_cache_key"])) and
      (not Map.has_key?(body, "model") or is_binary(body["model"])) and
      (not Map.has_key?(body, "safety_identifier") or is_binary(body["safety_identifier"])) and
      client_metadata?(Map.get(body, "client_metadata", %{}))
  end

  defp client_metadata?(metadata) when is_map(metadata),
    do: Enum.all?(metadata, fn {key, value} -> is_binary(key) and is_binary(value) end)

  defp client_metadata?(_), do: false

  defp reasoning?(nil), do: true

  defp reasoning?(reasoning) when is_map(reasoning) do
    Enum.all?(reasoning, fn
      {"effort", effort} -> effort in ~w(none minimal low medium high xhigh)
      {"summary", summary} -> summary in ~w(auto concise detailed)
      {"context", context} -> context == "all_turns"
      _ -> false
    end)
  end

  defp reasoning?(_), do: false

  defp registered_text(nil, _shape), do: {:ok, nil}

  defp registered_text(text, shape) when is_map(text) do
    formats = [%{"type" => "text"} | Map.get(shape, "text_formats", [])]

    with true <- Enum.all?(Map.keys(text), &(&1 in ~w(format verbosity))),
         true <- not Map.has_key?(text, "verbosity") or text["verbosity"] in ~w(low medium high),
         format <- Map.get(text, "format", %{"type" => "text"}),
         registered when is_map(registered) <- Enum.find(formats, &(&1 == format)) do
      {:ok, Map.put(text, "format", registered)}
    else
      _ -> {:error, :text_format_forbidden}
    end
  end

  defp registered_text(_, _), do: {:error, :text_format_forbidden}

  defp put_text(body, nil), do: Map.delete(body, "text")
  defp put_text(body, text), do: Map.put(body, "text", text)

  defp reasoning(value) do
    value = value || %{}
    effort = value["effort"]
    effort = if effort in ~w(none minimal low medium), do: effort, else: "medium"
    Map.put(value, "effort", effort)
  end

  defp safety_identifier(tenant) do
    key = Application.fetch_env!(:clay, :gateway_safety_key)
    :crypto.mac(:hmac, :sha256, key, tenant) |> Base.url_encode64(padding: false)
  end
end
