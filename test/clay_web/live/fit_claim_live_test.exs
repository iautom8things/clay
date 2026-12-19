defmodule ClayWeb.FitClaimLiveTest do
  # shared: application config fit_claims, hosted, role, upload_s3 and related settings is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui
  @moduletag :openscad
  use Oban.Testing, repo: Clay.Repo
  import Phoenix.LiveViewTest
  alias Clay.{FitClaims, History, Projects, Usage}

  setup :register_and_log_in_local_owner

  setup %{scope: scope} do
    tmp = Path.join(System.tmp_dir!(), "clay_fit_claim_#{System.unique_integer([:positive])}")
    workspace = Application.fetch_env!(:clay, :workspace)
    Application.put_env(:clay, :workspace, tmp)

    on_exit(fn ->
      Application.put_env(:clay, :workspace, workspace)
      History.settle()
      File.rm_rf!(tmp)
    end)

    {:ok, project} = Projects.create(scope, "Tape holder")

    File.write!(
      Path.join(project.dir, ".clay/scene.json"),
      Jason.encode!(%{
        "version" => 1,
        "objects" => [
          %{
            "id" => "lid",
            "name" => "Lid",
            "role" => "part",
            "source" => %{"type" => "primitive", "shape" => "box", "size" => [20, 20, 2]}
          }
        ]
      })
    )

    %{project: project, fixtures: Application.app_dir(:clay, "priv/static/gallery/fit-coupon")}
  end

  defp photo(fixtures, file),
    do: %{name: file, content: File.read!(Path.join(fixtures, file)), type: "image/png"}

  defp credits_account(scope) do
    now = DateTime.add(DateTime.utc_now(), -10, :second)

    {:ok, _} =
      Usage.configure_account(scope.tenant_id, :credits, now, DateTime.shift(now, month: 1))

    {:ok, _} = Usage.top_up(scope.tenant_id, :starter, "fit-claim-fixture")
  end

  test "a part's claim needs a photo on the mat, then asks for the fix",
       %{conn: conn, scope: scope, project: project, fixtures: fixtures} do
    credits_account(scope)
    {:ok, view, _} = live(conn, ~p"/p/#{project.id}?tab=objects&sel=lid")
    assert has_element?(view, "#fit-claim-lid", "Printed and didn't fit?")

    view |> element("#fit-claim-lid") |> render_click()
    assert has_element?(view, "#fit-claim-card", "Claim the fix for Lid")

    view
    |> file_input("#fit-claim-upload", :fit_photo, [photo(fixtures, "holes.png")])
    |> render_upload("holes.png")

    render_async(view, 30_000)
    assert has_element?(view, "#fit-claim-error", "No Clay mat markers found")
    assert FitClaims.by_part(project) == %{}

    view
    |> file_input("#fit-claim-upload", :fit_photo, [photo(fixtures, "clay-mat-a4.png")])
    |> render_upload("clay-mat-a4.png")

    render_async(view, 30_000)
    assert %{"lid" => %{paper: "a4", settled_at: nil}} = FitClaims.by_part(project)
    refute has_element?(view, "#fit-claim-card")
    assert has_element?(view, "textarea#composer", "The printed Lid didn't fit:")
    render_async(view, 60_000)
  end

  test "an open claim offers to describe the fix; without a managed account there is none",
       %{conn: conn, scope: scope, project: project} do
    {:ok, view, _} = live(conn, ~p"/p/#{project.id}?tab=objects&sel=lid")
    refute has_element?(view, "#fit-claim-lid")

    credits_account(scope)

    File.cp!(
      Path.join(Application.app_dir(:clay, "priv/static/gallery/fit-coupon"), "clay-mat-a4.png"),
      Path.join(project.dir, ".clay/media/mat.png")
    )

    {:ok, _} = FitClaims.open(scope, project, "lid", ".clay/media/mat.png")
    {:ok, view, _} = live(conn, ~p"/p/#{project.id}?tab=objects&sel=lid")
    assert has_element?(view, "#fit-claim-lid", "Fit claim open")

    view |> element("#fit-claim-describe-lid") |> render_click()
    assert has_element?(view, "textarea#composer", "The printed Lid didn't fit:")
  end

  # Hosted, a job hands the staged photo to the worker and
  # Clay.FitClaims.Hosted answers in the chat; the fix is on us. The chat
  # entries stand in for the job and the consumer here
  # (test/clay/runner/dispatch_test.exs, test/clay/fit_claims/hosted_test.exs
  # and test/clay/runner/hosted_turn_test.exs cover them); this is the UI's
  # side only.
  test "hosted Clay stages the photo and waits for the control plane's answer",
       %{conn: conn, scope: scope, project: project, fixtures: fixtures} do
    credits_account(scope)

    for key <- [:hosted, :role, :upload_s3, :fit_claims] do
      previous = Application.fetch_env(:clay, key)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:clay, key, value)
          :error -> Application.delete_env(:clay, key)
        end
      end)
    end

    Application.put_env(:clay, :hosted, true)
    Application.put_env(:clay, :role, :control)
    caps = Application.fetch_env!(:clay, :fit_claims)

    # Hosted Clay offers no claim until the config turns it on.
    {:ok, view, _} = live(conn, ~p"/p/#{project.id}?tab=objects&sel=lid")
    assert has_element?(view, "#checks-lid")
    refute has_element?(view, "#fit-claim-lid")
    render_hook(view, "fit_claim_open", %{"id" => "lid"})
    refute has_element?(view, "#fit-claim-card")
    render_async(view, 60_000)

    Application.put_env(:clay, :fit_claims, Map.put(caps, "hosted", true))

    Application.put_env(:clay, :upload_s3, %{
      bucket: "clay-upload-test",
      region: "us-east-1",
      access_key_id: "test-access",
      secret_access_key: "test-secret"
    })

    {:ok, view, _} = live(conn, ~p"/p/#{project.id}?tab=objects&sel=lid")
    # The scene's render writes into the project; let it finish first.
    render_async(view, 60_000)
    assert has_element?(view, "#fit-claim-lid", "The fix is on us")

    view |> element("#fit-claim-lid") |> render_click()
    assert has_element?(view, "#fit-claim-card", "The fix is on us")

    view
    |> file_input("#fit-claim-upload", :fit_photo, [photo(fixtures, "holes.png")])
    |> render_upload("holes.png")

    assert has_element?(view, "#fit-claim-checking")

    assert [%{"key" => key, "purpose" => %{"action" => "fit_claim", "part" => "lid"}}] =
             for(%{"staged_upload" => upload} <- Clay.Chat.history(project), do: upload)

    # The job that hands it to the worker, queued once per photo.
    assert_enqueued(
      worker: Clay.FitClaims.PhotoJob,
      args: %{project_id: project.id, key: key, part: "lid"}
    )

    Clay.Chat.append(project, :fit_claim,
      tone: "warn",
      part: "lid",
      opened: false,
      title: "No fit claim yet",
      text: "Clay couldn't find the mat in that photo."
    )

    assert has_element?(view, "#fit-claim-error", "Clay couldn't find the mat in that photo.")

    view
    |> file_input("#fit-claim-upload", :fit_photo, [photo(fixtures, "clay-mat-a4.png")])
    |> render_upload("clay-mat-a4.png")

    objects = Clay.Scene.load(project).objects
    sha = String.duplicate("a", 64)
    fields = %{part_id: "lid", photo: key, photo_sha256: sha, paper: "a4"}
    {:ok, _} = FitClaims.open_checked(project, objects, fields)

    Clay.Chat.append(project, :fit_claim,
      tone: "pass",
      part: "lid",
      opened: true,
      title: "Fit claim open: Lid",
      text: "The next change to Lid alone settles it."
    )

    refute has_element?(view, "#fit-claim-card")
    assert has_element?(view, "textarea#composer", "The printed Lid didn't fit:")
    render_async(view, 60_000)
  end
end
