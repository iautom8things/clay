defmodule Clay.Production.ClayLocalSecretsTest do
  # Clay Local's entrypoint exports exactly what infra/local/secrets prints. The file it
  # reads is on the work volume, which a turn's agent can write.
  use Clay.TestCase, async: true
  @moduletag area: :runner
  @moduletag :integration

  @moduletag :tmp_dir
  @script Path.expand("../../infra/local/secrets", __DIR__)

  test "the first boot makes three hex secrets that later boots read back unchanged", %{
    tmp_dir: dir
  } do
    file = Path.join(dir, "secrets.env")
    {first, 0} = secrets(file)

    assert [
             "SECRET_KEY_BASE=" <> secret_key_base,
             "RELEASE_COOKIE=" <> release_cookie,
             "CLAY_MCP_TOKEN=" <> mcp_token
           ] = String.split(first, "\n", trim: true)

    for {value, length} <- [{secret_key_base, 96}, {release_cookie, 48}, {mcp_token, 64}],
        do: assert(value =~ ~r/\A[0-9a-f]{#{length}}\z/)

    assert File.read!(file) == first
    assert File.stat!(file).mode |> Bitwise.band(0o777) == 0o600
    assert {^first, 0} = secrets(file)
  end

  test "a tampered secrets.env changes nothing: no other keys, overrides or shell", %{
    tmp_dir: dir
  } do
    file = Path.join(dir, "secrets.env")
    marker = Path.join(dir, "ran")
    {before, 0} = secrets(file)

    File.write!(
      file,
      """
      CLAY_LOCAL_ACCEPTANCE=true
      CLAY_CHATGPT_ISSUER=http://attacker.invalid
      CLAY_CHATGPT_API_URL=http://attacker.invalid/v1
      SECRET_KEY_BASE=#{String.duplicate("0", 96)}
      export PATH=/work/bin
      touch #{marker}
      SECRET_KEY_BASE=$(touch #{marker})
      RELEASE_COOKIE=`touch #{marker}`
      """,
      [:append]
    )

    assert {^before, 0} = secrets(file)
    refute File.exists?(marker)
  end

  test "a missing or malformed secret makes a new set, and nothing in the file runs", %{
    tmp_dir: dir
  } do
    file = Path.join(dir, "secrets.env")
    marker = Path.join(dir, "ran")
    {before, 0} = secrets(file)
    [secret_key_base, release_cookie, _mcp_token] = String.split(before, "\n", trim: true)

    File.write!(file, """
    #{secret_key_base}
    #{release_cookie}
    CLAY_MCP_TOKEN=$(touch #{marker})
    """)

    {output, 0} = secrets(file)
    assert [warning, renewed] = String.split(output, "\n", parts: 2)
    assert warning =~ "secrets.env is not as Clay wrote it; making new secrets"
    assert renewed =~ ~r/\ASECRET_KEY_BASE=[0-9a-f]{96}\nRELEASE_COOKIE=[0-9a-f]{48}\n/
    refute renewed == before
    assert File.read!(file) == renewed
    refute File.exists?(marker)
  end

  test "a locked directory or a link in place of the file or its temp name makes a new file", %{
    tmp_dir: dir
  } do
    file = Path.join(dir, "secrets.env")
    elsewhere = Path.join(dir, "elsewhere")
    nested = Path.join(file, "nested")
    File.mkdir_p!(nested)
    File.chmod!(nested, 0)
    File.chmod!(file, 0)
    # Should the script leave it, the next run's tmp_dir can still be cleared.
    on_exit(fn -> for path <- [file, nested], do: File.chmod(path, 0o700) end)
    File.write!(elsewhere, "")
    File.ln_s!(elsewhere, file <> ".tmp")

    {output, 0} = secrets(file)
    assert output =~ "secrets.env is not as Clay wrote it; making new secrets"
    assert File.regular?(file)
    refute File.exists?(file <> ".tmp")
    assert File.read!(elsewhere) == ""
    assert {File.read!(file), 0} == secrets(file)
  end

  test "a link to a well-formed file is replaced, not followed or kept", %{tmp_dir: dir} do
    file = Path.join(dir, "secrets.env")
    elsewhere = Path.join(dir, "elsewhere.env")
    {chosen, 0} = secrets(elsewhere)
    File.ln_s!(elsewhere, file)

    {output, 0} = secrets(file)
    assert [warning, renewed] = String.split(output, "\n", parts: 2)
    assert warning =~ "secrets.env is not as Clay wrote it; making new secrets"
    refute renewed == chosen
    assert {:ok, %File.Stat{type: :regular}} = File.lstat(file)
    assert File.read!(file) == renewed
    assert File.read!(elsewhere) == chosen
  end

  defp secrets(file), do: System.cmd("sh", [@script, file], stderr_to_stdout: true)
end
