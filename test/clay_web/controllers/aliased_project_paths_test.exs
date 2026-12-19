defmodule ClayWeb.AliasedProjectPathsTest do
  # shared: application config workspace is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :storage

  setup :register_and_log_in_local_owner

  alias Clay.{Chat, Project, Projects}
  alias Clay.MCP.Tools
  alias ClayWeb.ChatComponents

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    workspace = Path.join(tmp, "workspace")
    aliased = Path.join(tmp, "alias")
    File.mkdir_p!(workspace)
    File.ln_s!(workspace, aliased)
    previous = Application.fetch_env!(:clay, :workspace)
    Application.put_env(:clay, :workspace, aliased)
    on_exit(fn -> Application.put_env(:clay, :workspace, previous) end)
    {:ok, project} = Projects.create("Alias paths")
    File.mkdir_p!(Project.path(project, "out"))
    File.write!(Project.path(project, "out/picture.png"), "picture")
    %{project: project, image: ".clay/out/picture.png"}
  end

  test "question pictures stay relative and resolve to a served project URL", %{
    project: p,
    image: image
  } do
    assert %{isError: false} =
             Tools.call(
               "ask_user",
               %{
                 "question" => "Which?",
                 "options" => [%{"label" => "Picture", "image" => image}, "Other"]
               },
               p.slug
             )

    assert [%{"kind" => "question", "options" => [%{"image" => ^image}, "Other"]}] =
             Chat.history(p)

    assert_picture_url(p, image)
  end

  test "show_image stores relative paths for both aliased and canonical inputs", %{
    project: p,
    image: image
  } do
    assert {:ok, canonical} = Projects.safe_path(p, image)

    for path <- [Path.join(p.dir, image), canonical] do
      assert %{isError: false} = Tools.call("show_image", %{"path" => path}, p.slug)
    end

    assert [%{"path" => ^image}, %{"path" => ^image}] = Chat.history(p)
    assert_picture_url(p, image)
    url = Project.url(p, canonical)
    assert URI.parse(url).path == "/files/#{p.id}/#{image}"

    assert response(
             get(log_in_user(build_conn(), Clay.Accounts.local_owner!()), url),
             200
           ) == "picture"
  end

  defp assert_picture_url(project, image) do
    url = ChatComponents.image_url(project, image)
    assert URI.parse(url).path == "/files/#{project.id}/#{image}"

    assert response(
             get(log_in_user(build_conn(), Clay.Accounts.local_owner!()), url),
             200
           ) == "picture"
  end
end
