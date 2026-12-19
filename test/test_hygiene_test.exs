defmodule Clay.TestHygieneTest do
  use Clay.TestCase, async: true
  @moduletag area: :runner
  @moduletag spec: "clay.test_suite.hygiene"

  alias Clay.TestAreas

  setup_all do
    sources =
      for file <- Path.wildcard("test/**/*.{ex,exs}") do
        {:ok, source} = :file.read_file(file, [:raw])
        {file, Code.string_to_quoted_with_comments!(source)}
      end

    %{sources: sources}
  end

  test "test sources explain serialization and sleeps, isolate config, and classify tools", %{
    sources: sources
  } do
    errors =
      Enum.flat_map(sources, fn {file, parsed} ->
        for {line, message} <- Clay.TestHygiene.violations(parsed),
            do: "#{file}:#{line}: #{message}"
      end)

    assert errors == [], Enum.join(errors, "\n")
  end

  test "checks modules independently and ignores comments and quoted source strings" do
    source = """
    defmodule Integrated do
      use Clay.TestCase, async: true
      @moduletag :integration
    end
    defmodule Unsafe do
      use Clay.TestCase, async: true
      # Application.put_env(:clay, :ignored, true)
      @example "Process.sleep(10)"
      test "unsafe" do
        Application.put_env(:clay, :workspace, "/tmp")
        Application.delete_env(:clay, :workspace)
        System.cmd("node", [])
        Process.sleep(1)
        :timer.sleep(1)
      end
    end
    defmodule Serial do
      use Clay.TestCase, async: false
    end
    """

    errors = Clay.TestHygiene.violations(source)
    assert length(errors) == 6
    assert Enum.any?(errors, fn {_, message} -> message =~ "Application.put_env" end)
    assert Enum.any?(errors, fn {_, message} -> message =~ "Application.delete_env" end)
  end

  test "omitting async still needs a shared-resource reason for the default serial case" do
    source = "defmodule Implicit do\n  use Clay.TestCase\nend"
    assert [{2, message}] = Clay.TestHygiene.violations(source)
    assert message =~ "async: false needs"
  end

  test "reasoned exceptions and integration modules pass" do
    source = """
    defmodule Safe do
      # shared: application workspace config is global
      use Clay.TestCase, async: false
      @moduletag :integration
      test "tool" do
        Application.put_env(:clay, :workspace, "/tmp")
        System.cmd("node", [])
        # sleep-ok: measures the real elapsed billing interval
        Process.sleep(1)
      end
    end
    defmodule Stub do
      use Clay.TestCase, async: true
      test "stub" do
        # tool-stub: node is a generated shell fixture
        System.cmd(node, [])
      end
    end
    """

    assert Clay.TestHygiene.violations(source) == []

    assert [{_, _}] =
             Clay.TestHygiene.violations(
               String.replace(
                 source,
                 "sleep-ok: measures the real elapsed billing interval",
                 "sleep-ok: "
               )
             )
  end

  test "a reel writer sync keeps its bounded default" do
    source = """
    defmodule Syncs do
      use Clay.TestCase, async: true
      test "syncs" do
        :ok = Clay.Studio.ReelWriter.sync(Clay.Studio.ReelWriter, :infinity)
        :ok = writer |> ReelWriter.sync(:infinity)
        :ok = ReelWriter.sync()
        :ok = ReelWriter.sync(writer)
      end
    end
    """

    assert [{4, message}, {5, _}] = Clay.TestHygiene.violations(source)
    assert message =~ "5 s default"
  end

  @tag spec: "clay.test_suite.areas"
  test "every test module declares exactly one known area matching the ownership map", %{
    sources: sources
  } do
    known_tags = Enum.map(TestAreas.all(), &[&1])

    errors =
      Enum.flat_map(sources, fn {file, {ast, _comments}} ->
        mapped = TestAreas.for_path(file)

        for {module, tags} <- TestAreas.module_areas(ast),
            String.ends_with?(file, "_test.exs"),
            tags not in known_tags or mapped != tags,
            do: "#{file}: #{module} has #{inspect(tags)}, mapped to #{inspect(mapped)}"
      end)

    assert errors == [], Enum.join(errors, "\n")
  end
end
