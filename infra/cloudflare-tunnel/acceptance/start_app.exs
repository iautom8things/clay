config = Config.Reader.read!(Path.join(__DIR__, "loopback.exs"))

[clay: Application.get_all_env(:clay)]
|> Config.Reader.merge(config)
|> Application.put_all_env()

{:ok, _applications} = Application.ensure_all_started(:clay)
