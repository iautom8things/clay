defmodule Clay.Guide.PageTest do
  # shared: application config chrome is global
  use Clay.TestCase, async: false
  @moduletag area: :print

  alias Clay.Guide.Page

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    previous = Application.fetch_env(:clay, :chrome)
    log = Path.join(tmp_dir, "profiles")
    chrome = Path.join(tmp_dir, "chrome")

    # Records the profile it was given and whether it was a new, empty folder, then
    # writes the PDF the way Chrome reports one.
    File.write!(chrome, """
    #!/bin/sh
    for arg; do
      case $arg in
        --user-data-dir=*) profile=${arg#*=} ;;
        --print-to-pdf=*) pdf=${arg#*=} ;;
      esac
    done
    if [ -d "$profile" ] && [ ! -L "$profile" ] && [ -z "$(ls -A "$profile")" ]; then
      echo "$profile fresh" >> '#{log}'
    else
      echo "$profile not-fresh" >> '#{log}'
    fi
    printf '%%PDF-1.4' > "$pdf"
    echo "8 bytes written to file $pdf"
    """)

    File.chmod!(chrome, 0o755)
    Application.put_env(:clay, :chrome, chrome)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:clay, :chrome, value)
        :error -> Application.delete_env(:clay, :chrome)
      end
    end)

    %{log: log}
  end

  test "each Chrome run gets a new, empty profile under a name nobody could prepare", %{
    tmp_dir: tmp_dir,
    log: log
  } do
    html = Path.join(tmp_dir, "guide.html")
    File.write!(html, "<p>Guide</p>")

    for n <- 1..2, do: assert({:ok, _} = Page.pdf(html, Path.join(tmp_dir, "guide-#{n}.pdf")))

    runs = log |> File.read!() |> String.split("\n", trim: true) |> Enum.map(&String.split/1)
    assert [[first, "fresh"], [second, "fresh"]] = runs
    assert first != second

    for profile <- [first, second] do
      assert Path.basename(profile) =~ ~r/\Aclay-chrome-[0-9a-f]{24}\z/
      refute File.exists?(profile)
    end
  end
end
