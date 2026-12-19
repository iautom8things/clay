defmodule Clay.Runner.Protocol do
  @moduledoc """
  Strict runner wire schemas. Unknown fields and coercible types are rejected.

  A schema is `{required, fields}`, or a list of them when a payload takes one
  of several shapes (`checkpoint` answers with a version or a reason).
  """

  @max_sequence 9_223_372_036_854_775_807
  @max_url 8_192
  # Plain HTTP reaches only this machine or Docker's host, for local fixtures.
  @local_hosts ~w(127.0.0.1 localhost ::1 host.docker.internal)

  @events %{
    "progress" => {[], %{"text" => :text}},
    "chat" => {["text"], %{"text" => :text}},
    "artifact" =>
      {["key", "sha256", "size"],
       %{"key" => :key, "sha256" => :sha256, "size" => :size, "name" => :name}},
    "checkpoint" => {["sha256", "size"], %{"sha256" => :sha256, "size" => :size}},
    "fit_claim" =>
      {["key", "sha256", "size", "part", "paper"],
       %{"key" => :key, "sha256" => :sha256, "size" => :size, "part" => :name, "paper" => :name}},
    "fit_claim_refused" =>
      {["key", "part", "reason"], %{"key" => :key, "part" => :name, "reason" => :name}},
    "turn_completed" => {[], %{}},
    "stopped" => {[], %{"reason" => :name}},
    "command_ack" => {["command_seq"], %{"command_seq" => :sequence}}
  }

  @commands %{
    "restore" =>
      {["version", "slug", "main"],
       %{
         "version" => :version,
         "slug" => :name,
         "main" => :name,
         "url" => :url,
         "source" => :text,
         "settings" => :text
       }},
    "turn" => {["text"], %{"text" => :text, "fresh" => :flag}},
    # `fields` is the JSON of a flat map of S3 POST fields, which S3 checks.
    "stage" => {["url", "fields"], %{"url" => :url, "fields" => :text}},
    "checkpoint" => [{["version"], %{"version" => :version}}, {["reason"], %{"reason" => :name}}],
    "stop" => {[], %{}},
    "fit_photo" =>
      {["key", "url", "name", "part"],
       %{"key" => :key, "url" => :url, "name" => :name, "part" => :name}}
  }

  def join(message), do: validate(message, {["event_ack"], %{"event_ack" => :cursor}})

  def command(%{"seq" => seq, "kind" => kind, "payload" => payload} = message)
      when map_size(message) == 3 do
    with true <- sequence?(seq), :ok <- payload(:command, kind, payload) do
      :ok
    else
      _ -> {:error, :invalid_command}
    end
  end

  def command(_), do: {:error, :invalid_command}

  def resume(message),
    do:
      validate(message, {
        ["event_ack", "command_ack"],
        %{"event_ack" => :cursor, "command_ack" => :cursor}
      })

  def acknowledgement(message, previous, sent) do
    with :ok <- validate(message, {["event_ack"], %{"event_ack" => :sequence}}),
         ack = message["event_ack"],
         true <- ack > previous and ack === sent do
      :ok
    else
      _ -> {:error, :invalid_acknowledgement}
    end
  end

  def event(%{"seq" => seq, "kind" => kind, "payload" => payload} = message)
      when map_size(message) == 3 do
    with true <- sequence?(seq), :ok <- payload(:event, kind, payload) do
      :ok
    else
      _ -> {:error, :invalid_event}
    end
  end

  def event(_), do: {:error, :invalid_event}

  def payload(direction, kind, payload) do
    schemas = if direction == :event, do: @events, else: @commands

    case Map.fetch(schemas, kind) do
      {:ok, schema} -> validate(payload, schema)
      :error -> {:error, :invalid_event}
    end
  end

  def sequence?(value),
    do: is_integer(value) and value > 0 and value <= @max_sequence

  @doc """
  Whether `uri` may carry a session's traffic: HTTPS, or plain HTTP only to
  127.0.0.1, localhost, ::1 or host.docker.internal.
  """
  @spec allowed_origin?(URI.t()) :: boolean()
  def allowed_origin?(%URI{scheme: "https", host: host}), do: is_binary(host) and host != ""
  def allowed_origin?(%URI{scheme: "http", host: host}), do: host in @local_hosts
  def allowed_origin?(_uri), do: false

  defp validate(value, [_ | _] = schemas) do
    if Enum.any?(schemas, &(validate(value, &1) == :ok)),
      do: :ok,
      else: {:error, :invalid_payload}
  end

  defp validate(value, {required, fields}) when is_map(value) and not is_struct(value) do
    if Enum.all?(required, &Map.has_key?(value, &1)) and
         Enum.all?(value, fn {key, item} ->
           case Map.fetch(fields, key) do
             {:ok, type} -> valid?(item, type)
             :error -> false
           end
         end) do
      :ok
    else
      {:error, :invalid_payload}
    end
  end

  defp validate(_, _), do: {:error, :invalid_payload}

  defp valid?(value, :sequence), do: sequence?(value)
  defp valid?(value, :cursor), do: value === 0 or sequence?(value)
  defp valid?(value, :version), do: value === 0 or sequence?(value)
  defp valid?(value, :flag), do: value === true
  defp valid?(value, :size), do: is_integer(value) and value in 1..300_000_000
  defp valid?(value, :text), do: text?(value, 65_525)
  defp valid?(value, :name), do: text?(value, 256) and byte_size(value) > 0
  defp valid?(value, :url), do: url?(value)

  defp valid?(value, :key),
    do: text?(value, 512) and Clay.Storage.valid_key?(value)

  defp valid?(value, :sha256),
    do: is_binary(value) and byte_size(value) == 64 and Regex.match?(~r/\A[0-9a-f]{64}\z/, value)

  defp url?(value) do
    with true <- text?(value, @max_url),
         {:ok, %URI{userinfo: nil, fragment: nil} = uri} <- URI.new(value) do
      allowed_origin?(uri)
    else
      _ -> false
    end
  end

  @doc "Whether `value` is text the wire takes: UTF-8, no NUL, at most `limit` bytes."
  @spec text?(term(), non_neg_integer()) :: boolean()
  def text?(value, limit),
    do:
      is_binary(value) and byte_size(value) <= limit and String.valid?(value) and
        not String.contains?(value, <<0>>)
end
