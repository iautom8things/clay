defmodule Clay.ReservationsRuntimeTest do
  # shared: runtime configuration reads and changes the process environment
  use Clay.TestCase, async: false
  @moduletag area: :runner

  @runtime Path.expand("../../config/runtime.exs", __DIR__)
  @vars ~w(DATABASE_URL SECRET_KEY_BASE TURNSTILE_SITE_KEY TURNSTILE_SECRET_KEY TURNSTILE_HOSTNAME CLAY_MAIL_FROM AWS_REGION AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY)

  setup do
    previous = Map.new(@vars, &{&1, System.get_env(&1)})
    for key <- @vars, do: System.delete_env(key)
    System.put_env("DATABASE_URL", "ecto://local@localhost/reservations_runtime_test")
    System.put_env("SECRET_KEY_BASE", String.duplicate("test", 16))
    System.put_env("CLAY_MAIL_FROM", "clay@example.com")

    on_exit(fn ->
      for {key, value} <- previous do
        if value, do: System.put_env(key, value), else: System.delete_env(key)
      end
    end)

    :ok
  end

  test "production with no Turnstile configuration disables reservations but keeps account mail" do
    clay = config()
    assert clay[Clay.Turnstile][:site_key] == nil
    assert clay[Clay.Turnstile][:secret_key] == nil
    refute clay[Clay.Turnstile][:allow_test_keys]
    assert clay[Clay.Mailer][:adapter] == Clay.Mailer.SES
    assert clay[:mail_from] == "clay@example.com"
  end

  test "production rejects every partial Turnstile configuration" do
    vars = ~w(TURNSTILE_SITE_KEY TURNSTILE_SECRET_KEY TURNSTILE_HOSTNAME)

    for present <- [[0], [1], [2], [0, 1], [0, 2], [1, 2]] do
      for var <- vars, do: System.delete_env(var)
      for index <- present, do: System.put_env(Enum.at(vars, index), "configured-value")

      assert_raise RuntimeError,
                   "Production reservations require real Turnstile keys and a hostname",
                   fn -> config() end
    end
  end

  test "testing keys are permitted only in development and tests" do
    for env <- [:dev, :test] do
      clay = @runtime |> Config.Reader.read!(env: env, target: :host) |> Keyword.fetch!(:clay)
      assert clay[Clay.Turnstile][:allow_test_keys]
    end
  end

  test "production rejects both site and secret testing keys" do
    for {site, secret} <- [
          {"1x00000000000000000000AA", "real-secret"},
          {"real-site", "1x0000000000000000000000000000000AA"}
        ] do
      System.put_env("TURNSTILE_SITE_KEY", site)
      System.put_env("TURNSTILE_SECRET_KEY", secret)
      System.put_env("TURNSTILE_HOSTNAME", "clay.example")

      assert_raise RuntimeError,
                   "Production reservations require real Turnstile keys and a hostname",
                   fn ->
                     config()
                   end
    end
  end

  test "a configured production list uses SES, a verified sender and hostname verification" do
    System.put_env(%{
      "TURNSTILE_SITE_KEY" => "real-site",
      "TURNSTILE_SECRET_KEY" => "real-secret",
      "TURNSTILE_HOSTNAME" => "clay.example",
      "CLAY_MAIL_FROM" => "founders@clay.example",
      "AWS_REGION" => "us-east-1",
      "AWS_ACCESS_KEY_ID" => "test-access-key",
      "AWS_SECRET_ACCESS_KEY" => "test-secret-key"
    })

    clay = config()
    assert clay[Clay.Mailer][:adapter] == Clay.Mailer.SES
    assert clay[:reservation_sender] == {"Clay", "founders@clay.example"}
    assert clay[Clay.Turnstile][:hostname] == "clay.example"
  end

  defp config do
    @runtime |> Config.Reader.read!(env: :prod, target: :host) |> Keyword.fetch!(:clay)
  end
end
