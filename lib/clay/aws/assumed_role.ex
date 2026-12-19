defmodule Clay.AWS.AssumedRole do
  @moduledoc """
  Temporary keys for roles control assumes through STS, signed with the
  instance role's keys (`Clay.AWS.InstanceRole`). The ECS launcher signs with
  the sandbox account's launch role this way.

  A role's keys are fetched on first use and kept until 15 minutes before they
  expire; the next call after that asks STS again. STS is asked about a role
  at most once every 30 seconds, failed or not, so keys that come back already
  near expiry (say on a fast clock) don't send every call to STS. Meanwhile
  the old keys are still handed out until five minutes before they expire.
  """
  use GenServer
  require Logger
  alias Clay.AWS.InstanceRole

  @duration to_timeout(hour: 1)
  @refresh_before to_timeout(minute: 15)
  @retry to_timeout(second: 30)
  @usable_for to_timeout(minute: 5)
  @fields ~w(AccessKeyId SecretAccessKey SessionToken Expiration)

  def start_link(opts) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "The role's current keys, or `:aws_credentials_unavailable` without usable ones."
  def credentials(role_arn, server \\ __MODULE__) do
    GenServer.call(server, {:credentials, role_arn}, to_timeout(second: 10))
  catch
    :exit, _ -> {:error, :aws_credentials_unavailable}
  end

  @impl GenServer
  def init(opts) do
    region = Keyword.fetch!(opts, :region)

    {:ok,
     %{
       roles: %{},
       asked_at: %{},
       region: region,
       endpoint: Keyword.get(opts, :endpoint, "https://sts.#{region}.amazonaws.com"),
       instance_role: Keyword.get(opts, :instance_role, InstanceRole),
       retry: Keyword.get(opts, :retry, @retry)
     }}
  end

  @impl GenServer
  def handle_call({:credentials, arn}, _from, state) do
    state =
      if usable?(state.roles[arn], @refresh_before) or asked_recently?(state, arn),
        do: state,
        else: refresh(%{state | asked_at: Map.put(state.asked_at, arn, now())}, arn)

    reply =
      if usable?(state.roles[arn], @usable_for),
        do: {:ok, elem(state.roles[arn], 0)},
        else: {:error, :aws_credentials_unavailable}

    {:reply, reply, state}
  end

  defp refresh(state, arn) do
    case assume(arn, state) do
      {:ok, fetched} ->
        %{state | roles: Map.put(state.roles, arn, fetched)}

      {:error, status} ->
        Logger.warning(%{event: :aws_assume_role_failed, status: status})
        state
    end
  end

  defp usable?({_keys, expires_at}, margin),
    do: DateTime.diff(expires_at, DateTime.utc_now(), :millisecond) > margin

  defp usable?(nil, _margin), do: false

  defp asked_recently?(state, arn) do
    case state.asked_at[arn] do
      nil -> false
      asked_at -> now() - asked_at < state.retry
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  # The error carries STS's HTTP status: nil when it never answered, 200 when
  # its answer held no usable keys.
  defp assume(arn, state) do
    with {:ok, keys} <- InstanceRole.credentials(state.instance_role),
         {:ok, %{status: 200, body: body}} <-
           Req.post(state.endpoint,
             form: [
               Action: "AssumeRole",
               Version: "2011-06-15",
               RoleArn: arn,
               RoleSessionName: "clay-control",
               DurationSeconds: div(@duration, 1000)
             ],
             aws_sigv4: [
               service: :sts,
               region: state.region,
               access_key_id: keys.access_key_id,
               secret_access_key: keys.secret_access_key,
               token: keys.session_token
             ],
             retry: false,
             redirect: false,
             decode_body: false,
             connect_options: [timeout: to_timeout(second: 2)],
             receive_timeout: to_timeout(second: 3)
           ) do
      case parse(body) do
        {:ok, fetched} -> {:ok, fetched}
        :error -> {:error, 200}
      end
    else
      {:ok, %{status: status}} -> {:error, status}
      _ -> {:error, nil}
    end
  end

  defp parse(xml) do
    with false <- String.contains?(xml, "<!"),
         {:ok, document} <- scan(xml),
         [id, secret, token, expiration] when id != "" and secret != "" and token != "" <-
           Enum.map(@fields, &text(document, &1)),
         {:ok, expires_at, _offset} <- DateTime.from_iso8601(expiration) do
      keys = %{access_key_id: id, secret_access_key: secret, session_token: token}
      {:ok, {keys, expires_at}}
    else
      _ -> :error
    end
  end

  defp scan(xml) do
    {document, _rest} = xml |> String.to_charlist() |> :xmerl_scan.string(quiet: true)
    {:ok, document}
  rescue
    UnicodeConversionError -> :error
  catch
    :exit, _ -> :error
  end

  defp text(document, field) do
    ~c"/AssumeRoleResponse/AssumeRoleResult/Credentials/#{field}/text()"
    |> :xmerl_xpath.string(document)
    |> Enum.map(&elem(&1, 4))
    |> IO.chardata_to_string()
  end
end
