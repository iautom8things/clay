defmodule Clay.AWS do
  @moduledoc """
  The keys control's AWS clients sign with.

  On AWS they are temporary and read at call time, so they rotate:
  `:instance_role` names the EC2 instance role's (`Clay.AWS.InstanceRole`) and
  `{:assume_role, arn}` another role's, assumed with them
  (`Clay.AWS.AssumedRole`). Development and tests pass the keys themselves,
  `access_key_id`, `secret_access_key` and an optional `token`, or a function
  returning them.
  """
  alias Clay.AWS.{AssumedRole, InstanceRole}

  @doc """
  Req's `aws_sigv4` options: `signing` with its `:credentials` replaced by the
  keys they name, or `{:error, :aws_credentials_unavailable}` without usable ones.
  """
  def sigv4(signing) do
    {source, signing} = Keyword.pop(signing, :credentials)

    with {:ok, keys} <- keys(source),
         id when is_binary(id) and id != "" <- keys[:access_key_id],
         secret when is_binary(secret) and secret != "" <- keys[:secret_access_key] do
      token = if is_binary(keys[:token]), do: [token: keys[:token]], else: []
      {:ok, signing ++ [access_key_id: id, secret_access_key: secret] ++ token}
    else
      _ -> {:error, :aws_credentials_unavailable}
    end
  end

  defp keys(:instance_role), do: role_keys(InstanceRole.credentials())
  defp keys({:assume_role, arn}), do: role_keys(AssumedRole.credentials(arn))
  defp keys(provider) when is_function(provider, 0), do: keys(provider.())
  defp keys(keys) when is_list(keys), do: {:ok, keys}
  defp keys(_), do: :error

  defp role_keys({:ok, keys}) do
    {:ok,
     [
       access_key_id: keys.access_key_id,
       secret_access_key: keys.secret_access_key,
       token: keys.session_token
     ]}
  end

  defp role_keys(error), do: error
end
