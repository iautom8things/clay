defmodule Clay.Runner.FitPhoto do
  @moduledoc """
  The worker's check of a photo staged for a fit claim: `Clay.Runner.Driver` runs
  `check/2` for `fit_photo {key, url, name, part}` as soon as it arrives,
  since the signed GET expires in five minutes.

  The photo is streamed to `<dir>/<basename of key>`, outside the project
  and so outside every checkpoint, at most `Clay.Uploads.byte_limit/1` of
  `name`; passes `Clay.Uploads.Validation.validate/2`; is mat-checked by
  `Clay.FitClaims.Hosted.claim_event/3`; and is deleted. The answer is the
  event the driver emits: `fit_claim` with the photo's SHA-256 and size, or
  `fit_claim_refused {key, part, reason}`. The reason is one of:

    * `unreadable` - not an image Clay takes, over its limit, or one the
      check can't read;
    * `no_mat` - the mat's markers aren't in it;
    * `not_flat` - the markers don't fit a flat page;
    * `unavailable` - the photo couldn't be fetched or checked.

  Control shows fixed copy for each, never the check's words
  (`Clay.FitClaims.Hosted`).
  """

  alias Clay.FitClaims.Hosted
  alias Clay.Project
  alias Clay.Runner.Download
  alias Clay.Uploads
  alias Clay.Uploads.Validation

  @doc "Checks the photo `fit_photo` names in `dir`; returns the event's kind and payload."
  @spec check(map(), Path.t()) :: {String.t(), map()}
  def check(%{"key" => key, "url" => url, "name" => name, "part" => part}, dir) do
    photo = Path.basename(key)
    path = Path.join(dir, photo)
    upload = %{"key" => key, "purpose" => %{"action" => "fit_claim", "part" => part}}

    result =
      try do
        with {:ok, limit} <- limit(name),
             :ok <- download(url, path, limit),
             :ok <- validate(path, name) do
          mat_check(%Project{slug: "uploads", dir: dir}, upload, photo)
        end
      after
        File.rm(path)
      end

    case result do
      {:ok, claim} ->
        {"fit_claim", claim}

      {:refused, reason} ->
        {"fit_claim_refused", %{"key" => key, "part" => part, "reason" => reason}}
    end
  end

  defp limit(name) do
    case Uploads.byte_limit(name) do
      {:ok, limit} -> {:ok, limit}
      {:error, _} -> {:refused, "unreadable"}
    end
  end

  defp download(url, path, limit) do
    case Download.get(url, path, limit) do
      :ok -> :ok
      {:error, :too_large} -> {:refused, "unreadable"}
      {:error, _} -> {:refused, "unavailable"}
    end
  end

  defp validate(path, name) do
    case Validation.validate(path, name) do
      :ok -> :ok
      {:error, _} -> {:refused, "unreadable"}
    end
  end

  defp mat_check(project, upload, photo) do
    case Hosted.claim_event(project, upload, photo) do
      {:ok, claim} -> {:ok, claim}
      {:error, message} -> {:refused, reason(message)}
    end
  end

  # clay-py's mat-check says how to retake the photo in words
  # (py/src/clay_py/trace.py); these name the mat or its flatness. Anything
  # else, a timeout or a crash, is the check's own failure.
  defp reason("No Clay mat markers found" <> _), do: "no_mat"
  defp reason("Found only " <> _), do: "no_mat"
  defp reason("The markers in this photo are from " <> _), do: "no_mat"
  defp reason("The markers only fit to " <> _), do: "not_flat"
  defp reason("The markers don't fit a flat page" <> _), do: "not_flat"
  defp reason("Can't read " <> _), do: "unreadable"
  defp reason(_message), do: "unavailable"
end
