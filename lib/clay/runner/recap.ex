defmodule Clay.Runner.Recap do
  @moduledoc """
  What a hosted conversation said and did, oldest first: the user's
  messages, the agent's replies and questions, and the tools it ran.
  `Clay.Runner.Driver` starts a fresh thread from it when the gateway refuses
  the current one as too large. Each entry is cut to 2,000 bytes, and the newest are kept within
  12,000 bytes of prompt lines. The turn's own message goes in whole,
  outside that limit.

  It is kept in `.clay/codex/clay-recap.json`, inside the checkpoint. The
  agent can write that file, so a read takes at most 64 KiB of a list of
  `[role, text]` pairs, and anything else reads as empty.
  """

  alias Clay.Agent.Codex.Hosted

  @type role :: :user | :agent | :tool
  @type t :: [{role(), String.t()}]

  @entry 2_000
  @total 12_000
  @file_bytes 65_536
  @roles %{"user" => :user, "agent" => :agent, "tool" => :tool}

  @spec add(t(), role(), String.t()) :: t()
  def add(recap, role, text) do
    case entry(role, text) do
      nil -> recap
      entry -> keep_newest(recap ++ [entry])
    end
  end

  @doc """
  The first prompt of the fresh thread. `message` is the turn's message,
  which `recap` holds as its newest user entry, cut, or no longer holds once
  the turn's later entries pushed it out; the prompt has it whole.
  """
  @spec prompt(t(), String.t()) :: String.t()
  def prompt(recap, message) do
    """
    Clay started this conversation over: the last one grew larger than Clay's model gateway accepts. \
    The project's files are as they were, but earlier pictures and tool results are gone, \
    so look again before relying on them. What came before, oldest first:

    #{recap |> whole(String.replace(message, <<0>>, "")) |> Enum.map_join("\n", &line/1)}

    Carry on from the user's last message.\
    """
  end

  @spec read(Clay.Project.t()) :: t()
  def read(project) do
    path = path(project)

    with {:ok, %{type: :regular, size: size}} when size <= @file_bytes <- File.lstat(path),
         {:ok, json} <- File.read(path),
         {:ok, entries} when is_list(entries) <- Jason.decode(json),
         recap when is_list(recap) <- decode(entries, []) do
      keep_newest(recap)
    else
      _ -> []
    end
  end

  @doc "Replaces the file, whatever the agent left at its name."
  @spec write(Clay.Project.t(), t()) :: :ok | {:error, File.posix()}
  def write(project, recap) do
    path = path(project)
    File.rm(path)

    with :ok <- File.mkdir_p(Path.dirname(path)),
         do: File.write(path, Jason.encode!(for {role, text} <- recap, do: [role, text]))
  end

  defp path(project), do: Path.join(Hosted.home(project), "clay-recap.json")

  defp decode([], recap), do: Enum.reverse(recap)

  defp decode([[role, text] | rest], recap) when is_map_key(@roles, role) and is_binary(text) do
    case entry(Map.fetch!(@roles, role), text) do
      nil -> decode(rest, recap)
      entry -> decode(rest, [entry | recap])
    end
  end

  defp decode(_entries, _recap), do: :error

  defp entry(role, text) do
    case text |> String.replace(<<0>>, "") |> cut(@entry) do
      "" -> nil
      text -> {role, text}
    end
  end

  defp keep_newest(recap), do: drop_oldest(recap, Enum.sum_by(recap, &bytes/1))

  defp drop_oldest([oldest | rest], total) when total > @total,
    do: drop_oldest(rest, total - bytes(oldest))

  defp drop_oldest(recap, _total), do: recap

  defp whole(recap, ""), do: recap

  defp whole(recap, message) do
    case recap |> Enum.reverse() |> Enum.split_while(&(elem(&1, 0) != :user)) do
      {later, [{:user, _cut} | earlier]} ->
        Enum.reverse(earlier, [{:user, message} | Enum.reverse(later)])

      {_later, []} ->
        [{:user, message} | recap]
    end
  end

  # As the prompt prints it, with its newline.
  defp bytes(entry), do: byte_size(line(entry)) + 1

  defp line({role, text}), do: label(role) <> text

  defp label(:user), do: "User: "
  defp label(:agent), do: "You: "
  defp label(:tool), do: "You ran: "

  defp cut(text, limit) when byte_size(text) <= limit, do: text

  defp cut(text, limit) do
    text = binary_part(text, 0, limit)
    if String.valid?(text), do: text, else: cut(text, limit - 1)
  end
end
