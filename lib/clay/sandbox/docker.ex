defmodule Clay.Sandbox.Docker do
  @moduledoc "Docker Engine adapter. Named containers survive lost replies and retain exit evidence."
  @behaviour Clay.Sandbox
  alias Clay.Sandbox.HTTP

  @external_resource Path.expand("../../../infra/environment/worker-runtime.json", __DIR__)
  @runtime @external_resource |> File.read!() |> Jason.decode!()

  @impl Clay.Sandbox
  def prepare(_config, profile, identity) do
    if is_binary(profile[:image]) and String.contains?(profile.image, "@sha256:") do
      {:ok,
       %{
         "name" => "clay-" <> identity.id,
         "Image" => profile.image,
         "User" => @runtime["user"],
         "Cmd" => profile[:command] || [],
         "Env" =>
           Enum.map(Clay.Sandbox.environment(identity, profile), fn {k, v} -> k <> "=" <> v end),
         "Labels" => Clay.Sandbox.labels(identity),
         "HostConfig" => %{
           "AutoRemove" => false,
           "ReadonlyRootfs" => @runtime["readonlyRootFilesystem"],
           "Init" => @runtime["linuxParameters"]["initProcessEnabled"],
           "CapDrop" => @runtime["linuxParameters"]["capabilities"]["drop"],
           "SecurityOpt" => ["no-new-privileges:true"],
           "NetworkMode" => profile[:network] || "none",
           "Tmpfs" => %{
             "/tmp" => "rw,nosuid,size=256m",
             "/work" => "rw,nosuid,uid=10001,gid=10001,size=1g"
           }
         }
       }}
    else
      {:error, :unpinned_image}
    end
  end

  @impl Clay.Sandbox
  def start(config, request, bootstrap) do
    body =
      request
      |> Map.delete("name")
      |> Map.update!("Env", &(&1 ++ ["CLAY_BOOTSTRAP_TOKEN=" <> bootstrap]))

    with {:ok, status, _} <-
           HTTP.request(config, :post, "/containers/create?name=" <> request["name"], body),
         true <- status in [201, 409],
         {:ok, status, _} <-
           HTTP.request(config, :post, "/containers/" <> request["name"] <> "/start", nil),
         true <- status in [204, 304] do
      observe(config, request, [])
    else
      {:error, _} = error -> error
      _ -> {:error, :docker_start}
    end
  end

  @impl Clay.Sandbox
  def observe(config, request, known) do
    case HTTP.request(config, :get, "/containers/" <> request["name"] <> "/json", nil) do
      {:ok, 200,
       %{"Id" => id, "State" => %{"Status" => status}, "Config" => %{"Labels" => labels}} = task}
      when is_binary(id) and is_map(labels) ->
        expected = request["Labels"]["clay:attempt-id"]

        if labels["clay:attempt-id"] == expected and Enum.all?(known, &(&1 == id)) do
          state =
            case status do
              "created" -> "CREATED"
              "running" -> "RUNNING"
              "exited" -> "STOPPED"
              "dead" -> "STOPPED"
              _ -> "PENDING"
            end

          {:ok,
           [
             %{
               id: id,
               status: state,
               started_by: expected,
               created_at: Clay.Sandbox.timestamp(task["Created"]),
               stopped_at: Clay.Sandbox.timestamp(task["State"]["FinishedAt"])
             }
           ]}
        else
          {:error, :task_identity_mismatch}
        end

      {:ok, 404, _} when known == [] ->
        {:ok, []}

      {:error, _} = error ->
        error

      _ ->
        {:error, :docker_observation}
    end
  end

  @impl Clay.Sandbox
  def stop(config, _request, id) do
    case HTTP.request(config, :post, "/containers/" <> id <> "/stop?t=1", nil) do
      {:ok, status, _} when status in [204, 304] -> :ok
      {:error, _} = error -> error
      _ -> {:error, :docker_stop}
    end
  end
end
