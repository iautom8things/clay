defmodule ClayWeb.RequestLogging do
  @moduledoc "Keeps email-link credentials out of endpoint request logs."

  def log_level(conn) do
    case Enum.map(conn.path_info, &URI.decode/1) do
      ["users", "log-in", _token | _] -> false
      _ -> :info
    end
  end
end
