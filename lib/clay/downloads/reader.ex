defmodule Clay.Downloads.Reader do
  @moduledoc "Read only a no-follow descriptor matching the admitted file identity."

  def read(path, stat) do
    executable = Application.app_dir(:clay, "priv/native/download-reader")
    args = Enum.map([path, stat.major_device, stat.inode, stat.size], &to_string/1)

    case System.cmd(executable, args) do
      {data, 0} when byte_size(data) <= stat.size -> {:ok, data}
      _ -> {:error, :invalid_file}
    end
  end
end
