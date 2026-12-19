defmodule Clay.Cli do
  @moduledoc """
  Runs the JSON-lines helper CLIs (`clay-py`, `clay-capture`).

  Each prints `{"event": ...}` lines on stdout and finishes with one `done` or
  `error` event. Progress events go to `on_event`. `:timeout` is an absolute
  limit in milliseconds and defaults to 30 minutes. `:idle_timeout` defaults
  to the same limit and can stop a silent helper sooner. A helper's error is
  its event's message, or the whole event with `error_event: true`.
  `:on_timeout` receives `:idle` or `:deadline` before returning a timeout error.
  """

  require Logger

  def py(args, opts \\ []) do
    with :ok <- py_available(args),
         :ok <- processing_available(args) do
      run_py(args, opts)
    end
  end

  defp processing_available(["mat" | _]), do: :ok

  defp processing_available(args) do
    command = List.first(args)

    with :ok <- Clay.Uploads.worker_only() do
      args
      |> Enum.chunk_every(2, 1, :discard)
      |> Enum.filter(fn [flag, _] ->
        flag in ~w(--input --mesh --model --ref --stl) or
          (flag == "--image" and command in ["trace", "mat-check", "fit-coupon"])
      end)
      |> Enum.reduce_while(:ok, fn [flag, path], :ok ->
        result =
          if flag == "--image",
            do: Clay.Uploads.Validation.validate_image(path),
            else: Clay.Uploads.Validation.validate(path)

        case result do
          :ok -> {:cont, :ok}
          error -> {:halt, error}
        end
      end)
    end
  end

  defp py_available(["image3d" | _]), do: Clay.Hosted.local_only()

  defp py_available(_) do
    if Clay.Hosted.enabled?() and
         not File.dir?(Path.join(Application.fetch_env!(:clay, :py_project), ".venv")),
       do: {:error, Clay.Hosted.message()},
       else: :ok
  end

  defp run_py(args, opts) do
    uv = System.find_executable("uv") || Path.expand("~/.local/bin/uv")
    project = Application.fetch_env!(:clay, :py_project)

    argv =
      ["run", "--quiet"] ++ Clay.Hosted.uv_flags() ++ ["--project", project, "clay-py" | args]

    opts =
      Keyword.update(opts, :env, Clay.Hosted.env(), fn env ->
        Enum.reject(env, fn {key, _} -> key in ["CLAY_HOSTED", "CLAY_ROLE"] end) ++
          Clay.Hosted.env()
      end)

    run(uv, argv, opts)
  end

  def capture(args, opts \\ []) do
    with :ok <- Clay.Hosted.mac_only() do
      run(Application.fetch_env!(:clay, :capture_bin), args, opts)
    end
  end

  def run(exe, args, opts) do
    callbacks = {opts[:on_event] || fn _ -> :ok end, opts[:on_timeout] || fn _ -> :ok end}
    timeout = opts[:timeout] || to_timeout(minute: 30)

    port =
      Clay.Process.open(
        exe,
        args,
        Keyword.merge(opts, line: Clay.Process.max_line(), timeout: timeout)
      )

    deadline = System.monotonic_time(:millisecond) + timeout

    try do
      case collect(port, callbacks, opts[:idle_timeout] || timeout, deadline, nil, nil, "") do
        {:error, %{"message" => msg}} = error ->
          if opts[:error_event], do: error, else: {:error, msg}

        result ->
          result
      end
    after
      Clay.Process.close(port)
    end
  end

  defp collect(
         port,
         {on_event, on_timeout} = callbacks,
         timeout,
         deadline,
         final,
         invalid_event,
         partial
       ) do
    if System.monotonic_time(:millisecond) >= deadline do
      timed_out(port, on_timeout, :deadline)
    else
      remaining = max(deadline - System.monotonic_time(:millisecond), 0)

      receive do
        {^port, {:data, {:noeol, chunk}}} ->
          if byte_size(partial) + byte_size(chunk) > Clay.Process.max_line() do
            Clay.Process.stop(port)
            {:error, "stdout line limit exceeded"}
          else
            collect(port, callbacks, timeout, deadline, final, invalid_event, partial <> chunk)
          end

        {^port, {:data, {:eol, chunk}}} ->
          if byte_size(partial) + byte_size(chunk) > Clay.Process.max_line() do
            Clay.Process.stop(port)
            {:error, "stdout line limit exceeded"}
          else
            line = partial <> chunk

            {final, invalid_event} =
              case Jason.decode(line) do
                {:ok, %{"event" => e} = event} when e in ["done", "error"] ->
                  {event, nil}

                {:ok, %{"event" => _} = event} ->
                  on_event.(event)
                  {final, invalid_event}

                _ ->
                  Logger.debug("[REDACTED]")
                  {final, if(event_line?(line), do: line, else: invalid_event)}
              end

            collect(port, callbacks, timeout, deadline, final, invalid_event, "")
          end

        {^port, {:exit_status, status}} ->
          case {status, final, invalid_event} do
            {124, _, _} ->
              on_timeout.(:deadline)
              {:error, "timed out"}

            {125, _, _} ->
              {:error, "stdout limit exceeded"}

            {0, %{"event" => "done"} = done, _} ->
              {:ok, done}

            {_, %{"event" => "error", "message" => _} = error, _} ->
              {:error, error}

            {_, _, bad} when is_binary(bad) ->
              snippet = bad |> String.trim() |> String.slice(0, 200)
              {:error, "clay-py's result wasn't valid JSON: #{snippet}"}

            _ ->
              {:error, "exited with status #{status} without a result"}
          end
      after
        min(timeout, remaining) ->
          timed_out(port, on_timeout, if(timeout < remaining, do: :idle, else: :deadline))
      end
    end
  end

  defp event_line?(line), do: line =~ ~r/\A\s*\{\s*"event"\s*:/

  defp timed_out(port, on_timeout, reason) do
    on_timeout.(reason)
    Clay.Process.stop(port)
    {:error, "timed out"}
  end
end
