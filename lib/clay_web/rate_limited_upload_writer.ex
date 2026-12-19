defmodule ClayWeb.RateLimitedUploadWriter do
  @moduledoc "Checks upload admission before the temporary file accepts any bytes."
  @behaviour Phoenix.LiveView.UploadWriter
  alias Phoenix.LiveView.UploadTmpFileWriter

  @impl Phoenix.LiveView.UploadWriter
  def init(opts) do
    with :ok <- Clay.Admission.check(:uploads, opts[:scope], opts[:ip]) do
      UploadTmpFileWriter.init([])
    else
      {:error, reason} ->
        if view = opts[:view], do: send(view, {:upload_rate_limited, reason})
        {:error, Clay.Admission.message(reason)}
    end
  end

  @impl Phoenix.LiveView.UploadWriter
  def meta(state), do: UploadTmpFileWriter.meta(state)

  @impl Phoenix.LiveView.UploadWriter
  def write_chunk(data, state), do: UploadTmpFileWriter.write_chunk(data, state)

  @impl Phoenix.LiveView.UploadWriter
  def close(state, reason), do: UploadTmpFileWriter.close(state, reason)
end
