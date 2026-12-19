defmodule Clay.Settings do
  @moduledoc """
  Tenant settings (docs/PLUGINS.md 4.11) live on the tenant row. Pass a scope
  or project to read its printer, preferences, and measured fits. The local
  owner imports `<workspace>/.clay-settings.json` once, without changing it:

      {"version": 1, "printer": "x1c",
       "fits": {"x1c/pla": {"press": 0.05, "slip": 0.15, "free": 0.3, "hole": 0.05, "slop": 0.12,
                            "measured_at": "...", "run": "...", "note": "..."}}}

  Fit values are mm per side. Unmeasured, every reader gets the defaults,
  which are the numbers Clay used before fits were measured.

  A hosted worker has no tenant row: its session's `restore` brings the
  tenant's printer, printers and fits (`export/1`), and the driver points
  `:settings_file` at them for the session.
  """

  import Ecto.Query
  alias Clay.{Authz, Project, Repo}
  alias Clay.Accounts.{Scope, Tenant}
  alias Clay.Sessions.Session

  @printers %{
    "x1c" => %{
      "id" => "x1c",
      "title" => "Bambu Lab X1C",
      "bed" => [256, 256, 250],
      "usable" => [244, 244, 250],
      "machine" => "Bambu Lab X1 Carbon 0.4 nozzle",
      "process" => "0.20mm Standard @BBL X1C",
      "filaments" => %{
        "pla" => "Bambu PLA Basic @BBL X1C",
        "pla_matte" => "Bambu PLA Matte @BBL X1C",
        "petg" => "Bambu PETG HF @BBL X1C",
        "abs" => "Bambu ABS @BBL X1C"
      }
    },
    "a1mini" => %{
      "id" => "a1mini",
      "title" => "Bambu Lab A1 mini",
      "bed" => [180, 180, 180],
      "usable" => [168, 168, 180],
      "machine" => "Bambu Lab A1 mini 0.4 nozzle",
      "process" => "0.20mm Standard @BBL A1M",
      "filaments" => %{
        "pla" => "Bambu PLA Basic @BBL A1M",
        "pla_matte" => "Bambu PLA Matte @BBL A1M",
        "petg" => "Bambu PETG HF @BBL A1M"
      }
    }
  }
  @default_printer "x1c"
  @fit %{"press" => 0.05, "slip" => 0.2, "free" => 0.4, "hole" => 0.0, "slop" => 0.15}
  @ranges %{
    "press" => {0, 1},
    "slip" => {0, 1},
    "free" => {0, 1},
    "hole" => {-0.3, 0.5},
    "slop" => {0, 1}
  }
  @fit_extras ~w(note run tried measured_at)

  @type printer :: %{String.t() => term()}

  @doc "The printers Clay knows, by id."
  @spec printers() :: %{String.t() => printer()}
  def printers, do: @printers
  def printers(scope), do: Map.merge(@printers, read(scope)["printers"] || %{})

  @doc "Printer `id`, or the default printer for nil. Nil for an unknown id."
  @spec printer(String.t() | nil) :: printer() | nil
  def printer(id \\ nil)
  def printer(nil), do: @printers[default_printer()]
  def printer(id), do: @printers[id]

  def printer(scope, nil), do: printers(scope)[default_printer(scope)]
  def printer(scope, id), do: printers(scope)[id]

  @doc ~s(The default printer's id: `"printer"` in the settings file, else "x1c".)
  @spec default_printer() :: String.t()
  def default_printer, do: default_printer(nil)

  def default_printer(scope) do
    id = read(scope)["printer"]
    if Map.has_key?(printers(scope), id), do: id, else: @default_printer
  end

  @doc "Compact printer payload for the 3D CAD stage's live build-volume overlay."
  @spec stage_printer(term()) :: map()
  def stage_printer(scope) do
    p = printer(scope, nil) || @printers[@default_printer]
    format_stage_printer(p)
  end

  @doc "All known printers formatted for the 3D CAD stage, sorted by bed volume ascending."
  @spec stage_printers(term()) :: [map()]
  def stage_printers(scope) do
    scope
    |> printers()
    |> Map.values()
    |> Enum.map(&format_stage_printer/1)
    |> Enum.sort_by(fn %{"bed" => [w, d, h], "id" => id} -> {w * d * h, id} end)
  end

  defp format_stage_printer(%{"id" => id} = p) do
    title = p["title"] || id
    bed = p["bed"] || [256, 256, 250]

    %{
      "id" => id,
      "title" => title,
      "short_name" => String.replace_prefix(title, "Bambu Lab ", ""),
      "bed" => bed,
      "usable" => p["usable"] || bed
    }
  end

  @doc """
  The fit for `printer_id` (nil: the default printer) and `material` (nil:
  pla): `press`, `slip`, `free`, `hole`, `slop` in mm, and `source`,
  "measured" when a measured fit is saved, else "default".
  """
  @spec fit(String.t() | nil, String.t() | nil) :: map()
  def fit(printer_id \\ nil, material \\ nil), do: fit(nil, printer_id, material)

  def fit(scope, printer_id, material) do
    case read(scope)["fits"][key(scope, printer_id, material)] do
      %{} = saved ->
        @fit
        |> Map.merge(Map.take(saved, Map.keys(@fit) ++ @fit_extras))
        |> Map.put("source", "measured")

      _ ->
        Map.put(@fit, "source", "default")
    end
  end

  @doc false
  def proposal_measurements(%Clay.Project{parent_id: id}) when not is_nil(id),
    do:
      {:error,
       "A proposal can't change your saved shop measurements. Use the number in this part and say so in your summary."}

  def proposal_measurements(_scope), do: :ok

  @doc "The fit values Clay uses when nothing was measured."
  @spec default_fit() :: map()
  def default_fit, do: @fit

  @doc """
  Saves a measured fit for `printer_id` and `material`. `values` may give any
  of the five fit keys (the rest keep their current value), `note`, `run` and
  `tried` (the fit keys read off a print); a nil `note`, `run` or `tried`
  clears it. Every fit value must lie between 0 and 1 mm (`hole` between -0.3
  and 0.5). Returns the fit as `fit/2` will. The hosted worker refuses:
  fits are saved on the Printer fit page (/fit), on control.
  """
  @spec put_fit(String.t() | nil, String.t() | nil, map()) :: {:ok, map()} | {:error, String.t()}
  def put_fit(printer_id, material, values), do: put_fit(nil, printer_id, material, values)

  def put_fit(scope, printer_id, material, values) when is_map(values) do
    values = Map.new(values, fn {k, v} -> {to_string(k), v} end)

    with :ok <- saved_here(),
         :ok <- proposal_measurements(scope),
         :ok <- known_printer(scope, printer_id),
         :ok <- fit_errors(values) do
      key = key(scope, printer_id, material)

      locked(scope, fn ->
        settings = read(scope)
        current = settings |> get_in(["fits", key]) |> Kernel.||(@fit)

        saved =
          current
          |> Map.merge(Map.take(values, Map.keys(@fit) ++ @fit_extras))
          |> Map.reject(fn {_key, value} -> is_nil(value) end)
          |> Map.put("measured_at", DateTime.utc_now() |> DateTime.to_iso8601())

        settings
        |> Map.put("version", 1)
        |> Map.update("fits", %{key => saved}, &Map.put(&1, key, saved))
        |> then(&write(scope, &1))
      end)
      |> case do
        :ok -> {:ok, fit(scope, printer_id, material)}
        {:error, _} = error -> error
      end
    end
  end

  @doc """
  What the user measured of laser material `id` (`Clay.Laser.sheet/2` merges
  it over the catalog): `thickness`, `kerf`, `press`, `slip`, `free`,
  `note` and `measured_at`, or nil when nothing was recorded. Stored under
  `"laser"`, keyed `"p3/<material>"`.
  """
  def laser(scope, id), do: get_in(read(scope), ["laser", "p3/#{id}"])

  @doc """
  Saves measured laser values for material `id`, merged over what was saved;
  a nil value clears that key. `Clay.Laser.put_sheet/3` validates them first.
  """
  def put_laser(scope, id, values) when is_map(values) do
    with :ok <- laser_saved_here() do
      key = "p3/#{id}"

      locked(scope, fn ->
        settings = read(scope)

        saved =
          (get_in(settings, ["laser", key]) || %{})
          |> Map.merge(values)
          |> Map.reject(fn {_key, value} -> is_nil(value) end)
          |> Map.put("measured_at", DateTime.utc_now() |> DateTime.to_iso8601())

        settings
        |> Map.put("version", 1)
        |> Map.update("laser", %{key => saved}, &Map.put(&1, key, saved))
        |> then(&write(scope, &1))
      end)
    end
  end

  @doc "Where the settings live."
  @spec file() :: Path.t()
  def file do
    Application.get_env(:clay, :settings_file) ||
      Path.join(Application.fetch_env!(:clay, :workspace), ".clay-settings.json")
  end

  # The hosted worker's settings file is its session's copy, and the
  # tenant's fits live on control.
  defp laser_saved_here do
    if Clay.Hosted.role() == :worker,
      do: {:error, "Measured laser sheets are saved from Clay on the Mac, not a hosted session"},
      else: :ok
  end

  defp saved_here do
    if Clay.Hosted.role() == :worker,
      do:
        {:error,
         "Fits are saved on the Printer fit page in the app, and design sessions started after that use them"},
      else: :ok
  end

  defp key(scope, printer_id, material),
    do: "#{printer_id || default_printer(scope)}/#{material || "pla"}"

  defp known_printer(_scope, nil), do: :ok

  defp known_printer(scope, id) do
    if Map.has_key?(printers(scope), id),
      do: :ok,
      else:
        {:error,
         "no printer #{inspect(id)} (#{printers(scope) |> Map.keys() |> Enum.join(", ")})"}
  end

  defp fit_errors(values) do
    errors =
      for {k, v} <- values, k not in @fit_extras do
        case @ranges[k] do
          nil ->
            "#{k} isn't a fit value (#{Enum.join(Map.keys(@fit), ", ")})"

          {lo, hi} ->
            unless is_number(v) and v >= lo and v <= hi,
              do: "#{k} must be a number of mm between #{lo} and #{hi}"
        end
      end

    case Enum.reject(errors, &is_nil/1) do
      [] -> :ok
      errors -> {:error, Enum.join(errors, "; ")}
    end
  end

  @doc "Printer, fits, and other saved preferences for an authorized tenant."
  def preferences(%Scope{} = scope) do
    :ok = Authz.authorize(scope, :read, {:tenant, scope.tenant_id})
    read(scope)
  end

  def put_preferences(%Scope{} = scope, values) when is_map(values) do
    :ok = Authz.authorize(scope, :write, {:tenant, scope.tenant_id})

    locked(scope, fn ->
      write(scope, Map.merge(read(scope), Map.drop(values, ["fits", "laser"])))
    end)
  end

  @doc """
  The settings a hosted session's worker reads, as JSON: its tenant's
  `printer`, custom `printers`, `fits` and measured `laser` sheets, nothing else.
  """
  @spec export(%Session{}) :: {:ok, String.t()} | {:error, :forbidden}
  def export(%Session{tenant_id: id} = session) do
    with :ok <- Authz.authorize(session, :read, {:tenant, id}) do
      {:ok,
       Repo.get!(Tenant, id).settings
       |> Map.take(~w(printer printers fits laser))
       |> Jason.encode!()}
    end
  end

  @doc "Imports the local owner's legacy settings once, preserving the original file."
  def import_local!(tenant_id) do
    query = from t in Tenant, where: t.id == ^tenant_id

    # Every project listing asks; once imported, the answer never changes and nothing is
    # written, so no inspection is revoked (Clay.CutPlan.Inspections).
    if Repo.one!(from t in query, select: t.settings_imported),
      do: {:ok, :ok},
      else: import_once(tenant_id, query)
  end

  defp import_once(tenant_id, query) do
    Clay.CutPlan.Inspections.with_mutation({:tenant, tenant_id}, fn ->
      Repo.transact(fn ->
        imported? =
          Repo.one!(from t in query, select: t.settings_imported, lock: "FOR UPDATE")

        unless imported? do
          settings =
            case File.read(file()) do
              {:ok, json} -> Jason.decode!(json)
              {:error, :enoent} -> %{}
              {:error, reason} -> raise File.Error, reason: reason, action: "read", path: file()
            end

          true = is_map(settings)

          Repo.update_all(query, set: [settings: settings, settings_imported: true])
        end

        {:ok, :ok}
      end)
    end)
  end

  defp read(nil), do: read_local()
  defp read(%Project{tenant_id: nil}), do: read_local()
  defp read(%Project{tenant_id: id}), do: Repo.get!(Tenant, id).settings
  defp read(%Scope{} = scope), do: preferences_for_scope(scope)

  defp preferences_for_scope(scope) do
    :ok = Authz.authorize(scope, :read, {:tenant, scope.tenant_id})
    Repo.get!(Tenant, scope.tenant_id).settings
  end

  defp write(nil, settings), do: write_local(settings)
  defp write(%Project{tenant_id: nil}, settings), do: write_local(settings)
  defp write(%Project{tenant_id: id}, settings), do: write_tenant(id, settings)

  defp write(%Scope{} = scope, settings) do
    :ok = Authz.authorize(scope, :write, {:tenant, scope.tenant_id})
    write_tenant(scope.tenant_id, settings)
  end

  defp write_tenant(id, settings) do
    Repo.get!(Tenant, id) |> Ecto.Changeset.change(settings: settings) |> Repo.update!()
    :ok
  end

  defp read_local do
    with {:ok, json} <- File.read(file()),
         {:ok, %{} = map} <- Jason.decode(json) do
      map
    else
      _ -> %{}
    end
  end

  defp write_local(settings) do
    path = file()
    tmp = "#{path}.#{System.unique_integer([:positive])}.tmp"

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(tmp, [Jason.encode_to_iodata!(settings, pretty: true), "\n"]),
         :ok <- File.rename(tmp, path) do
      :ok
    else
      {:error, reason} ->
        File.rm(tmp)
        {:error, "can't write #{path}: #{:file.format_error(reason)}"}
    end
  end

  defp locked(%Scope{tenant_id: id}, fun), do: locked_tenant(id, fun)
  defp locked(%Project{tenant_id: id}, fun) when not is_nil(id), do: locked_tenant(id, fun)
  defp locked(_scope, fun), do: locked_local(fun)

  defp locked_tenant(id, fun) do
    Clay.CutPlan.Inspections.with_mutation({:tenant, id}, fn ->
      Repo.transact(fn ->
        Repo.one!(from t in Tenant, where: t.id == ^id, lock: "FOR UPDATE")
        {:ok, fun.()}
      end)
      |> elem(1)
    end)
  end

  defp locked_local(fun) do
    Clay.CutPlan.Inspections.with_mutation(:local_settings, fn ->
      :global.trans({__MODULE__, self()}, fun, [node()])
    end)
  end
end
