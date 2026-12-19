defmodule Clay.Sandbox.ErrorPathsTest do
  use Clay.TestCase, async: true
  @moduletag area: :runner
  alias Clay.Sandbox.{Docker, ECS, HTTP}

  defp config(body, content_type \\ "application/json") do
    %{
      endpoint: "http://sandbox.test",
      request_options: [
        plug: fn conn ->
          conn |> Plug.Conn.put_resp_content_type(content_type) |> Plug.Conn.send_resp(200, body)
        end
      ]
    }
  end

  test "AWS JSON responses must decode" do
    assert {:error, :invalid_json_response} =
             HTTP.request(
               config("{broken", "application/x-amz-json-1.1"),
               :get,
               "/",
               nil
             )

    assert {:ok, 200, %{}} =
             HTTP.request(
               config("{}", "application/x-amz-json-1.1"),
               :get,
               "/",
               nil
             )
  end

  test "ECS refuses tasks with missing or mismatched identities" do
    request = %{
      "cluster" => "cluster",
      "startedBy" => "attempt",
      "overrides" => %{"containerOverrides" => [%{"environment" => []}]}
    }

    for tasks <- ["not a list", [%{"taskArn" => "task", "startedBy" => "other"}]] do
      assert {:error, :invalid_tasks} =
               ECS.start(
                 config(Jason.encode!(%{"tasks" => tasks, "failures" => []})),
                 request,
                 "bootstrap"
               )
    end
  end

  test "Docker refuses an unpinned image and an observed task from another attempt" do
    assert {:error, :unpinned_image} = Docker.prepare(%{}, %{image: "clay:latest"}, %{})
    request = %{"name" => "clay-attempt", "Labels" => %{"clay:attempt-id" => "attempt"}}

    task = %{
      "Id" => "other",
      "State" => %{"Status" => "running"},
      "Config" => %{"Labels" => %{"clay:attempt-id" => "different"}}
    }

    assert {:error, :task_identity_mismatch} =
             Docker.observe(config(Jason.encode!(task)), request, [])
  end
end
