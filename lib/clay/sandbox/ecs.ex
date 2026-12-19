defmodule Clay.Sandbox.ECS do
  @moduledoc "ECS Fargate adapter with bounded discovery and strict observation validation."
  @behaviour Clay.Sandbox
  alias Clay.Sandbox.HTTP

  @impl Clay.Sandbox
  def prepare(config, profile, identity) do
    with true <-
           is_binary(profile[:task_definition]) and
             Regex.match?(~r/:\d+$/, profile.task_definition),
         {:ok, %{"taskDefinition" => definition}} <-
           call(config, "DescribeTaskDefinition", %{"taskDefinition" => profile.task_definition}),
         true <- valid_definition?(definition, profile) do
      {:ok,
       %{
         "cluster" => config.cluster,
         "taskDefinition" => profile.task_definition,
         "launchType" => "FARGATE",
         "count" => 1,
         "clientToken" => identity.id,
         "startedBy" => identity.id,
         "networkConfiguration" => %{
           "awsvpcConfiguration" => %{
             "subnets" => config.subnets,
             "securityGroups" => config.security_groups,
             "assignPublicIp" => "DISABLED"
           }
         },
         "tags" =>
           Enum.map(Clay.Sandbox.labels(identity), fn {k, v} -> %{"key" => k, "value" => v} end),
         "overrides" => %{
           "containerOverrides" => [
             %{
               "name" => profile.container,
               "environment" =>
                 Enum.map(Clay.Sandbox.environment(identity, profile), fn {k, v} ->
                   %{"name" => k, "value" => v}
                 end)
             }
           ]
         }
       }}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_task_definition}
    end
  end

  defp valid_definition?(definition, profile) when is_map(definition) do
    compatibilities = definition["requiresCompatibilities"]

    definition["taskDefinitionArn"] == profile.task_definition and
      definition["taskRoleArn"] in [nil, ""] and
      definition["networkMode"] == "awsvpc" and
      is_list(compatibilities) and "FARGATE" in compatibilities and
      case definition["containerDefinitions"] do
        [%{"name" => name, "image" => image}] ->
          name == profile.container and image == profile.image

        _ ->
          false
      end
  end

  defp valid_definition?(_, _), do: false

  @impl Clay.Sandbox
  def start(config, request, bootstrap) do
    body =
      update_in(request, ["overrides", "containerOverrides"], fn [container] ->
        [
          Map.update!(
            container,
            "environment",
            &(&1 ++ [%{"name" => "CLAY_BOOTSTRAP_TOKEN", "value" => bootstrap}])
          )
        ]
      end)

    with {:ok, %{"tasks" => tasks, "failures" => []}} <- call(config, "RunTask", body),
         {:ok, [_] = tasks} <- normalize(tasks, request) do
      {:ok, tasks}
    else
      {:error, _} = error -> error
      _ -> {:error, :uncertain_launch}
    end
  end

  @impl Clay.Sandbox
  def observe(config, request, known) do
    with {:ok, live} <-
           list(config, %{"cluster" => request["cluster"], "startedBy" => request["startedBy"]}),
         {:ok, stopped} <-
           list(config, %{"cluster" => request["cluster"], "desiredStatus" => "STOPPED"}),
         ids = Enum.uniq(known ++ live ++ stopped),
         {:ok, tasks} <- describe(config, request, ids),
         true <- Enum.all?(known, fn id -> Enum.any?(tasks, &(&1.id == id)) end) do
      {:ok, tasks}
    else
      {:error, _} = error -> error
      _ -> {:error, :missing_known_task}
    end
  end

  defp describe(config, request, ids) do
    ids
    |> Enum.chunk_every(100)
    |> Enum.reduce_while({:ok, []}, fn batch, {:ok, acc} ->
      with {:ok, %{"tasks" => tasks, "failures" => []}} <-
             call(config, "DescribeTasks", %{
               "cluster" => request["cluster"],
               "tasks" => batch,
               "include" => ["TAGS"]
             }),
           true <- is_list(tasks) and Enum.all?(tasks, &is_map/1),
           true <- Enum.sort(Enum.map(tasks, & &1["taskArn"])) == Enum.sort(batch),
           matching = Enum.filter(tasks, &(&1["startedBy"] == request["startedBy"])),
           {:ok, normalized} <- normalize(matching, request) do
        {:cont, {:ok, acc ++ normalized}}
      else
        {:error, _} = error -> {:halt, error}
        _ -> {:halt, {:error, :invalid_observation}}
      end
    end)
  end

  defp list(config, filter, seen \\ MapSet.new(), acc \\ []) do
    with true <- MapSet.size(seen) < 100,
         {:ok, %{"taskArns" => ids} = response} <- call(config, "ListTasks", filter),
         true <- is_list(ids) and Enum.all?(ids, &is_binary/1) do
      case response["nextToken"] do
        nil ->
          {:ok, Enum.uniq(acc ++ ids)}

        token when is_binary(token) ->
          if MapSet.member?(seen, token),
            do: {:error, :pagination_cycle},
            else:
              list(
                config,
                Map.put(filter, "nextToken", token),
                MapSet.put(seen, token),
                acc ++ ids
              )

        _ ->
          {:error, :invalid_listing}
      end
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_listing}
    end
  end

  defp normalize(tasks, request) when is_list(tasks) do
    if Enum.all?(tasks, fn task ->
         is_map(task) and is_binary(task["taskArn"]) and task["startedBy"] == request["startedBy"] and
           task["clusterArn"] == request["cluster"] and
           task["lastStatus"] in [
             "PROVISIONING",
             "PENDING",
             "ACTIVATING",
             "RUNNING",
             "DEACTIVATING",
             "STOPPING",
             "DEPROVISIONING",
             "STOPPED"
           ]
       end) do
      {:ok,
       Enum.map(
         tasks,
         &%{
           id: &1["taskArn"],
           status: &1["lastStatus"],
           started_by: &1["startedBy"],
           created_at: Clay.Sandbox.timestamp(&1["createdAt"]),
           stopped_at: Clay.Sandbox.timestamp(&1["stoppedAt"])
         }
       )}
    else
      {:error, :invalid_tasks}
    end
  end

  defp normalize(_, _), do: {:error, :invalid_tasks}

  @impl Clay.Sandbox
  def stop(config, request, id) do
    case call(config, "StopTask", %{
           "cluster" => request["cluster"],
           "task" => id,
           "reason" => "Clay durable stop intent"
         }) do
      {:ok, %{"task" => %{"taskArn" => ^id}}} -> :ok
      {:error, _} = error -> error
      _ -> {:error, :uncertain_stop}
    end
  end

  defp call(config, action, body) do
    headers = [
      {"content-type", "application/x-amz-json-1.1"},
      {"x-amz-target", "AmazonEC2ContainerServiceV20141113." <> action}
    ]

    case HTTP.request(config, :post, "/", body, headers) do
      {:ok, 200, response} when is_map(response) -> {:ok, response}
      {:ok, status, _} -> {:error, {:ecs_response, status}}
      {:error, _} = error -> error
    end
  end
end
