defmodule Clay.AWS.InstanceRole do
  @moduledoc """
  The EC2 instance role's temporary keys, which control signs AWS S3 with.

  IMDSv2 hands them out: a PUT for a session token, then GETs for the role's
  name and its keys. They are fetched at start and again 15 minutes before
  they expire, or every 30 seconds while IMDS fails or still has the old set.
  Callers read them from an ETS table, so a slow IMDS never blocks a request.
  Keys with less than five minutes left, the life of a presigned URL or POST
  policy, are never handed out. AWS has the next set by then, so IMDS is
  asked again a second after the old set stops being handed out.

  A failed fetch logs `aws_credentials_failed` with IMDS's `status` when it
  answered, and `outcome` `timeout` when it didn't answer in time, else
  `error`.

  An S3 config with `credentials: :instance_role` gets the current keys from
  `put_credentials/2`; a config with its own keys (MinIO, development) is
  returned as it is.
  """
  use GenServer
  require Logger

  @endpoint "http://169.254.169.254"
  @credentials_path "/latest/meta-data/iam/security-credentials/"
  @refresh_before to_timeout(minute: 15)
  @retry to_timeout(second: 30)
  @usable_for to_timeout(minute: 5)
  @after_usable to_timeout(second: 1)

  def start_link(opts) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, Keyword.put(opts, :name, name), name: name)
  end

  @doc "Fills in `config`'s keys when it names the instance role."
  def put_credentials(config, server \\ __MODULE__)

  def put_credentials(%{credentials: :instance_role} = config, server) do
    with {:ok, keys} <- credentials(server), do: {:ok, Map.merge(config, keys)}
  end

  def put_credentials(config, _server), do: {:ok, config}

  @doc "The role's current keys, or `:aws_credentials_unavailable` without usable ones."
  def credentials(server \\ __MODULE__) do
    case :ets.lookup(server, :credentials) do
      [{:credentials, keys, expires_at}] ->
        if DateTime.diff(expires_at, now(server), :millisecond) > @usable_for,
          do: {:ok, keys},
          else: {:error, :aws_credentials_unavailable}

      [] ->
        {:error, :aws_credentials_unavailable}
    end
  rescue
    ArgumentError -> {:error, :aws_credentials_unavailable}
  end

  defp now(server), do: :ets.lookup_element(server, :clock, 2).()

  @impl GenServer
  def init(opts) do
    table = :ets.new(opts[:name], [:named_table, :protected, read_concurrency: true])

    clock = Keyword.get(opts, :clock, &DateTime.utc_now/0)
    :ets.insert(table, {:clock, clock})

    {:ok,
     refresh(%{
       table: table,
       endpoint: Keyword.get(opts, :endpoint, @endpoint),
       timeout: Keyword.get(opts, :timeout, to_timeout(second: 1)),
       clock: clock,
       request_options: Keyword.get(opts, :request_options, []),
       schedule: Keyword.get(opts, :schedule, &Process.send_after(&1, :refresh, &2)),
       timer: nil
     })}
  end

  @impl GenServer
  def handle_info(:refresh, state), do: {:noreply, refresh(state)}
  def handle_info(_message, state), do: {:noreply, state}

  # One timer at a time: a refresh sent by hand replaces the scheduled one.
  defp refresh(state) do
    if state.timer, do: Process.cancel_timer(state.timer)

    delay =
      case fetch(state.endpoint, state.timeout, state.request_options) do
        {:ok, keys, expires_at} ->
          :ets.insert(state.table, {:credentials, keys, expires_at})
          next(DateTime.diff(expires_at, state.clock.(), :millisecond))

        {:error, failure} ->
          Logger.warning(Map.merge(%{event: :aws_credentials_failed, outcome: :error}, failure))
          @retry
      end

    %{state | timer: state.schedule.(self(), delay)}
  end

  # AWS has the next set at least five minutes before these expire, which is
  # when they stop being handed out: a retry never waits past that.
  defp next(left) do
    cond do
      left - @refresh_before > @retry -> left - @refresh_before
      left - @usable_for > 0 -> min(@retry, left - @usable_for + @after_usable)
      true -> @retry
    end
  end

  defp fetch(endpoint, timeout, options) do
    imds =
      Req.new(
        base_url: endpoint,
        retry: false,
        redirect: false,
        decode_body: false,
        connect_options: [timeout: timeout],
        receive_timeout: timeout
      )
      |> Req.merge(options)

    with {:ok, token} <-
           body(
             Req.put(imds,
               url: "/latest/api/token",
               headers: [{"x-aws-ec2-metadata-token-ttl-seconds", "60"}]
             )
           ),
         imds = Req.merge(imds, headers: [{"x-aws-ec2-metadata-token", token}]),
         {:ok, roles} <- body(Req.get(imds, url: @credentials_path)),
         [role | _] <- String.split(roles, "\n", trim: true),
         path = @credentials_path <> URI.encode(role, &URI.char_unreserved?/1),
         {:ok, document} <- body(Req.get(imds, url: path)),
         {:ok,
          %{
            "Code" => "Success",
            "AccessKeyId" => access_key_id,
            "SecretAccessKey" => secret_access_key,
            "Token" => session_token,
            "Expiration" => expiration
          }} <- Jason.decode(document),
         {:ok, expires_at, _offset} <- DateTime.from_iso8601(expiration) do
      keys = %{
        access_key_id: access_key_id,
        secret_access_key: secret_access_key,
        session_token: session_token
      }

      {:ok, keys, expires_at}
    else
      {:failed, failure} -> {:error, failure}
      # An answer with no role, or a document that isn't usable keys.
      _ -> {:error, %{status: 200}}
    end
  end

  defp body({:ok, %Req.Response{status: 200, body: body}}), do: {:ok, body}
  defp body({:ok, %Req.Response{status: status}}), do: {:failed, %{status: status}}
  defp body({:error, %Req.TransportError{reason: :timeout}}), do: {:failed, %{outcome: :timeout}}
  defp body({:error, _exception}), do: {:failed, %{}}
end
