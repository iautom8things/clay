defmodule Clay.UploadsTest do
  # shared: application config hosted, role, upload_s3 is global
  use Clay.DataCase, async: false
  @moduletag area: :storage

  alias Clay.{Cli, Pipeline, Project, Uploads}
  alias Clay.Uploads.{PostPolicy, Validation}

  setup do
    previous =
      for key <- [:hosted, :role, :upload_s3], do: {key, Application.fetch_env(:clay, key)}

    Application.put_env(:clay, :hosted, true)
    Application.put_env(:clay, :role, :worker)
    dir = Path.join(System.tmp_dir!(), "clay-upload-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)

    on_exit(fn ->
      for {key, value} <- previous do
        case value do
          {:ok, value} -> Application.put_env(:clay, key, value)
          :error -> Application.delete_env(:clay, key)
        end
      end

      Clay.TestTasks.settle_and_rm_rf!(dir)
    end)

    user = Clay.AccountsFixtures.user_fixture()

    scope = Clay.Accounts.Scope.for_user(user)
    now = DateTime.utc_now()

    {:ok, _} =
      Clay.Usage.configure_account(scope.tenant_id, :credits, now, DateTime.shift(now, month: 1))

    {:ok, project} = Clay.Projects.create(scope, "Upload", workspace: dir)
    # These refusal tests prove uploads do not create the directory themselves.
    File.rm_rf!(Project.media_dir(project))
    %{dir: project.dir, scope: scope, project: project}
  end

  test "POST policy pins staging key, type ceiling, expiry and temporary credential", %{
    project: project
  } do
    config = signing_config()
    now = ~U[2026-10-05 16:00:00Z]

    for {name, limit} <- [
          {"photo.JPG", 25_000_000},
          {"model.3mf", 50_000_000},
          {"part.step", 100_000_000}
        ] do
      assert {:ok, post} = PostPolicy.sign(config, project.slug, name, now)
      assert post.url == "https://clay-upload-test.s3.us-east-1.amazonaws.com"
      assert String.starts_with?(post.fields["key"], "staging/upload/")
      assert String.ends_with?(post.fields["key"], String.downcase(Path.extname(name)))
      assert post.fields["x-amz-security-token"] == "test-session-token"
      policy = post.fields["policy"] |> Base.decode64!() |> Jason.decode!()
      assert policy["expiration"] == "2026-10-05T16:05:00Z"
      assert ["content-length-range", 1, limit] in policy["conditions"]
      assert %{"key" => post.fields["key"]} in policy["conditions"]
      assert %{"bucket" => config.bucket} in policy["conditions"]
      # Only images are hashed in the browser; S3 checks the digest.
      checksum? = name == "photo.JPG"
      assert %{"x-amz-checksum-algorithm" => "SHA256"} in policy["conditions"] == checksum?
      assert ["starts-with", "$x-amz-checksum-sha256", ""] in policy["conditions"] == checksum?
      assert Map.has_key?(post.fields, "x-amz-checksum-algorithm") == checksum?

      key =
        Enum.reduce(["20261005", "us-east-1", "s3", "aws4_request"], "AWS4test-secret", fn value,
                                                                                           key ->
          :crypto.mac(:hmac, :sha256, key, value)
        end)

      expected =
        :crypto.mac(:hmac, :sha256, key, post.fields["policy"]) |> Base.encode16(case: :lower)

      assert post.fields["x-amz-signature"] == expected
    end

    assert {:error, "Invalid hosted upload policy configuration"} =
             PostPolicy.sign(config, "../other", "photo.jpg", now)

    assert {:error, "Invalid hosted upload policy configuration"} =
             PostPolicy.sign(config, "upload", "clip.mp4", now)

    assert {:error, "Invalid hosted upload policy configuration"} =
             PostPolicy.sign(%{}, "upload", "photo.jpg", now)
  end

  test "oversized bytes, decoded pixels, bombs and traversal fail before the CLI parser", %{
    dir: dir
  } do
    huge = Path.join(dir, "huge.stl")
    {:ok, file} = File.open(huge, [:write, :binary])
    {:ok, _} = :file.position(file, 50_000_000)
    IO.binwrite(file, <<0>>)
    File.close(file)

    pixels = Path.join(dir, "pixels.png")
    File.write!(pixels, png(10_000, 10_000))
    bomb = archive(dir, "bomb.3mf", [{~c"3D/model.model", :binary.copy("0", 200_000)}])
    traversal = archive(dir, "traversal.usdz", [{~c"../escape.usda", "data"}])

    for {path, reason} <- [
          {huge, "Upload is missing, linked, empty, or exceeds its byte limit"},
          {pixels, "Upload rejected: decoded pixel limit"},
          {bomb, "Upload rejected: archive expansion ratio"},
          {traversal, "Upload rejected: archive absolute path or traversal"}
        ] do
      assert {:error, ^reason} = Validation.validate(path)
      output = Path.join(dir, "result.stl")

      assert {:error, ^reason} =
               Cli.py(
                 [
                   "normalize",
                   "--input",
                   path,
                   "--out-stl",
                   output,
                   "--out-glb",
                   output <> ".glb"
                 ],
                 on_event: fn _ -> flunk("format parser ran") end
               )

      refute File.exists?(output)
    end
  end

  test "safe archives and bounded images pass; links and disguised archives fail", %{
    dir: dir,
    project: project
  } do
    image = Path.join(dir, "image.png")
    File.write!(image, png(8000, 5000))
    assert :ok = Validation.validate(image)
    assert is_binary(Pipeline.store_upload(project, image, "image.png"))
    safe = archive(dir, "safe.3mf", [{~c"3D/model.model", "<model/>"}])
    assert :ok = Validation.validate(safe)
    assert :ok = Validation.validate(archive(dir, "safe.usdz", [{~c"root.usda", "#usda 1.0"}]))
    link = Path.join(dir, "linked.png")
    File.ln_s!(image, link)

    assert {:error, "Upload is missing, linked, empty, or exceeds its byte limit"} =
             Validation.validate(link)

    disguised = Path.join(dir, "disguised.stl")
    File.cp!(safe, disguised)

    assert {:error, "Upload rejected: archive disguised as another format"} =
             Validation.validate(disguised)
  end

  # A plugin request carries each object's source as a record, by project-
  # relative name; the plugin reads the copy Clay made, by absolute path.
  test "a plugin request's absolute files are inspected, its relative source names aren't", %{
    dir: dir
  } do
    link = Path.join(dir, "linked.stl")
    File.ln_s!("/etc/hosts", link)

    request = fn stl ->
      %{"object" => %{"stl" => stl, "source" => %{"type" => "mesh", "file" => "scan.stl"}}}
    end

    assert {:error, "Upload is missing, linked, empty, or exceeds its byte limit"} =
             Validation.validate_tree(request.(link))

    copy = Path.join(dir, "copy.stl")
    File.write!(copy, "solid empty\nendsolid empty\n")
    assert :ok = Validation.validate_tree(request.(copy))
  end

  test "direct CLI inputs reject unsupported archive formats before processing", %{dir: dir} do
    for extension <- ~w(.zip .tar.gz .tar.bz2 .bz2) do
      path = archive(dir, "bomb#{extension}", [{~c"../escape.stl", :binary.copy("0", 200_000)}])
      output = Path.join(dir, "analysis.json")

      assert {:error, "That file type is not available in hosted Clay"} =
               Cli.py(
                 ["analyze", "--mesh", path, "--out-json", output, "--out-dir", dir],
                 on_event: fn _ -> flunk("format parser ran") end
               )

      refute File.exists?(output)
    end
  end

  test "image consumers refuse mesh extensions and mismatched image headers", %{dir: dir} do
    for {name, reason} <- [
          {"bomb.stl", "That image type is not available in hosted Clay"},
          {"bomb.glb", "That image type is not available in hosted Clay"},
          {"bomb.jpg", "Upload rejected: invalid JPEG header"},
          {"bomb.png", "Upload rejected: decoded pixel limit"}
        ] do
      path = Path.join(dir, name)
      File.write!(path, png(8200, 5000))
      assert {:error, ^reason} = Validation.validate_image(path)
      assert {nil, nil} = Clay.Plugins.Inputs.image_size(path)

      assert {:error, ^reason} =
               Cli.py(["trace", "--image", path, "--out-dir", dir],
                 on_event: fn _ -> flunk("image parser ran") end
               )
    end
  end

  test "orient's image switch is not a file argument", %{dir: dir} do
    missing = Path.join(dir, "missing.stl")
    expected = Validation.validate(missing)
    assert {:error, "Upload is missing, linked, empty, or exceeds its byte limit"} = expected
    assert Cli.py(["orient", "--image", "--mesh", missing, "--out-dir", dir]) == expected
  end

  test "control and gateway refuse file inspection and helpers before reading bytes", %{
    dir: dir,
    project: project
  } do
    missing = Path.join(dir, "missing.heic")

    for role <- [:control, :gateway] do
      Application.put_env(:clay, :role, role)
      assert {:error, "File processing requires the Clay worker"} = Validation.validate(missing)

      assert {:error, "File processing requires the Clay worker"} =
               Validation.validate_image(missing)

      assert {:error, "File processing requires the Clay worker"} =
               Pipeline.store_upload(project, missing, "photo.heic")

      assert {nil, nil} = Clay.Plugins.Inputs.image_size(missing)

      assert {:error, "File processing requires the Clay worker"} =
               Cli.py(["trace", "--image", missing, "--out-dir", dir])

      assert {:error, "File processing requires the Clay worker"} =
               Cli.py(["normalize", "--input", "missing.3mf"])
    end

    refute File.exists?(Project.media_dir(project))
  end

  @tag spec: "clay.uploads.hosted_limits"
  test "hosted upload options use S3 and reject oversized metadata without file access", %{
    project: project,
    scope: scope
  } do
    Application.put_env(:clay, :role, :control)
    Application.put_env(:clay, :upload_s3, signing_config())
    opts = Uploads.options(accept: ["image/*"], max_file_size: 80_000_000)
    assert is_function(opts[:external], 2)
    refute ".stl" in opts[:accept]
    refute "video/*" in opts[:accept]

    socket = %Phoenix.LiveView.Socket{
      assigns: %{project: project, current_scope: scope, client_ip: {192, 0, 2, 99}}
    }

    entry = %Phoenix.LiveView.UploadEntry{client_name: "photo.png", client_size: 25_000_000}

    assert {:ok, %{uploader: "ClayS3", key: key} = metadata, ^socket} =
             Uploads.presign(entry, socket)

    assert String.starts_with?(key, "staging/#{project.id}/")

    assert :ok = Uploads.record(project, metadata, entry, %{"action" => "trace"})

    assert [%{"staged_upload" => %{"key" => ^key, "signed_at" => signed_at}}] =
             Clay.Chat.history(project)

    # The upload's expiry counts from when its policy was signed.
    assert {:ok, signed, 0} = DateTime.from_iso8601(signed_at)
    assert Calendar.strftime(signed, "%Y%m%dT%H%M%SZ") == metadata.fields["x-amz-date"]

    assert {:error, "Invalid staged upload"} =
             Uploads.record(project, %{key: "staging/other/photo.png"}, entry, %{})

    assert {:error, _, ^socket} = Uploads.presign(%{entry | client_size: 25_000_001}, socket)
    refute File.exists?(Project.media_dir(project))

    other = Clay.AccountsFixtures.user_fixture()

    Repo.get!(Clay.Projects.Record, project.id)
    |> Ecto.Changeset.change(tenant_id: other.tenant_id)
    |> Repo.update!()

    assert {:error, %{reason: :forbidden}, ^socket} = Uploads.presign(entry, socket)
  end

  test "on AWS the upload POST is signed with the instance role's keys, or refused without them",
       %{project: project, scope: scope} do
    keys = Clay.FakeIMDS.keys("ROLEKEY", "role-secret", "role-token", 3600)
    {agent, url} = Clay.FakeIMDS.start!(keys)
    start_supervised!({Clay.AWS.InstanceRole, endpoint: url})
    Application.put_env(:clay, :role, :control)

    Application.put_env(:clay, :upload_s3, %{
      bucket: "clay-upload-test",
      region: "us-east-1",
      credentials: :instance_role
    })

    socket = %Phoenix.LiveView.Socket{
      assigns: %{project: project, current_scope: scope, client_ip: {192, 0, 2, 98}}
    }

    entry = %Phoenix.LiveView.UploadEntry{client_name: "photo.png", client_size: 1_000}
    assert {:ok, %{fields: fields}, ^socket} = Uploads.presign(entry, socket)
    assert String.starts_with?(fields["x-amz-credential"], "ROLEKEY/")
    assert fields["x-amz-security-token"] == "role-token"

    signing_key =
      Enum.reduce(
        [String.slice(fields["x-amz-date"], 0, 8), "us-east-1", "s3", "aws4_request"],
        "AWS4role-secret",
        &:crypto.mac(:hmac, :sha256, &2, &1)
      )

    assert fields["x-amz-signature"] ==
             :crypto.mac(:hmac, :sha256, signing_key, fields["policy"])
             |> Base.encode16(case: :lower)

    Clay.FakeIMDS.set(agent, %{keys | "Expiration" => DateTime.to_iso8601(DateTime.utc_now())})
    send(Clay.AWS.InstanceRole, :refresh)
    :sys.get_state(Clay.AWS.InstanceRole)

    assert {:error, %{reason: "Uploads are unavailable right now. Try again in a minute."},
            ^socket} = Uploads.presign(entry, socket)

    for config <- [nil, [bucket: "clay-upload-test"]] do
      Application.put_env(:clay, :upload_s3, config)

      assert {:error, %{reason: "Hosted upload storage is not configured"}, ^socket} =
               Uploads.presign(entry, socket)
    end
  end

  @tag spec: ["clay.uploads.local_unrestricted", "clay.uploads.hosted_limits"]
  test "local mode bypasses rate-limited writer, lifts limits, and registers .scad MIME", %{
    dir: dir
  } do
    Application.put_env(:clay, :hosted, false)
    opts = [accept: :any, max_file_size: Uploads.max_file_size(2_000_000_000)]
    configured = Uploads.options(opts)
    assert configured == opts
    refute Keyword.has_key?(configured, :writer)
    refute Keyword.has_key?(configured, :external)
    assert Uploads.max_entries(8) == Uploads.local_max_entries()
    assert Uploads.max_entries(1) == Uploads.local_max_entries()
    assert Uploads.max_file_size(80_000_000) == Uploads.local_max_file_size()
    assert Validation.validate(Path.join(dir, "missing.mp4")) == :ok
    assert MIME.from_path("bracket.scad") == "text/x-openscad"

    # Hosted mode restores strict limits and parser ceiling.
    Application.put_env(:clay, :hosted, true)
    assert Uploads.max_entries(8) == 8
    assert Uploads.max_entries(1) == 1
    assert Uploads.max_file_size(2_000_000_000) == 100_000_000
    assert Uploads.hosted_parser_length() == 8_000_000
    assert Uploads.local_parser_length() > 100_000_000

    # ClayWeb.Plugs.Parsers switches limit at runtime based on Hosted.enabled?/0.
    parser_opts =
      ClayWeb.Plugs.Parsers.init(
        parsers: [:urlencoded, :multipart, :json],
        pass: ["*/*"],
        json_decoder: Phoenix.json_library()
      )

    assert %{hosted: hosted_cfg, local: local_cfg} = parser_opts
    assert hosted_cfg != local_cfg
  end

  defp signing_config do
    %{
      bucket: "clay-upload-test",
      region: "us-east-1",
      access_key_id: "test-access",
      secret_access_key: "test-secret",
      session_token: "test-session-token"
    }
  end

  defp archive(dir, name, entries) do
    {:ok, {_, bytes}} = :zip.create(~c"fixture.zip", entries, [:memory])
    path = Path.join(dir, name)
    File.write!(path, bytes)
    path
  end

  defp png(width, height) do
    data = <<width::32, height::32, 8, 2, 0, 0, 0>>
    <<0x89, "PNG\r\n", 0x1A, "\n">> <> chunk("IHDR", data) <> chunk("IEND", "")
  end

  defp chunk(type, data),
    do: <<byte_size(data)::32>> <> type <> data <> <<:erlang.crc32(type <> data)::32>>
end
