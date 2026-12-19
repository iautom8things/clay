defmodule Clay.FitCalibration do
  @moduledoc """
  The first-print onboarding. The user prints
  the fit coupon from `/fit-coupon`, tries the peg in each labeled hole, and
  reports the tightest hole it slides into and, if they tried, the tightest it
  presses into. `record/2` saves that as the tenant's fit profile for one
  printer and material (`Clay.Settings.put_fit/4`) and makes that printer the
  tenant's default, the one renders and exports use.

  Every later render reads the profile: `clay_fit`, catalog holes, press
  checks, and the pocket a holder carves around a fixture left at the default
  clearance (`Clay.Assembly`).

  Instead of picking the labels, the user can photograph the coupon on the
  Clay mat with the pegs left in their holes: `read_coupon/2` reads them off
  the photo for the user to check, and the save is `record/2` all the same.
  """

  require Logger

  alias Clay.Accounts.Scope
  alias Clay.{Cli, Settings}

  # The coupon's hole labels, mm per side (priv/static/gallery/fit-coupon/holes.scad).
  @labels [0.0, 0.05, 0.1, 0.15, 0.2, 0.25, 0.3, 0.4]
  @materials %{"pla" => "PLA", "pla_matte" => "PLA Matte", "petg" => "PETG", "abs" => "ABS"}
  @read_timeout to_timeout(minute: 2)

  @type profile :: %{
          printer: String.t(),
          printer_title: String.t(),
          material: String.t(),
          material_title: String.t(),
          fit: map()
        }

  @doc "The coupon's hole labels, mm of clearance per side."
  @spec labels() :: [float()]
  def labels, do: @labels

  @doc "A material id as people say it: `\"petg\"` is PETG."
  @spec material_title(String.t()) :: String.t()
  def material_title(id), do: Map.get(@materials, id, String.upcase(id))

  @doc "The materials `printer` has slicer profiles for, as `{title, id}`."
  @spec materials(Settings.printer()) :: [{String.t(), String.t()}]
  def materials(printer) do
    printer["filaments"] |> Map.keys() |> Enum.sort() |> Enum.map(&{material_title(&1), &1})
  end

  @doc """
  Saves what the user read off the coupon. `params` (string keys, form values)
  gives `printer`, `material`, `slip` (a label, required) and `press` (a label,
  or blank when they didn't try). Returns the saved fit as `Settings.fit/3`
  does, or `{:error, message}` saying what to change.
  """
  @spec record(Scope.t(), map()) :: {:ok, map()} | {:error, String.t()}
  def record(%Scope{} = scope, params) do
    with {:ok, printer} <- printer(scope, params["printer"]),
         {:ok, material} <- material(printer, params["material"]),
         {:ok, slip} <- reading(params["slip"], "Pick the tightest hole the peg slides into"),
         {:ok, press} <- optional_reading(params["press"]),
         :ok <- in_order(press, slip),
         values = readings(Settings.fit(scope, printer["id"], material), slip, press),
         {:ok, fit} <- Settings.put_fit(scope, printer["id"], material, values) do
      :ok = Settings.put_preferences(scope, %{"printer" => printer["id"]})
      {:ok, fit}
    end
  end

  @doc """
  Reads the coupon off `photo`, an image of it on the Clay mat with the peg
  left in the tightest hole it slides into and maybe a second peg in the
  tightest it presses into (`clay-py fit-coupon`, deterministic, no model).
  Returns the readings as `record/2` takes them, `%{"slip" => "0.10",
  "press" => ""}`, for the user to check before saving. A photo it can't read
  is `{:error, message}` saying how to retake it, which calls the photo
  `name`, the user's name for it; `clay-py` failing is `{:error, :unreadable}`.
  """
  @spec read_coupon(Path.t(), String.t()) :: {:ok, map()} | {:error, String.t() | :unreadable}
  def read_coupon(photo, name) do
    cli = Application.get_env(:clay, :fit_coupon_cli, &Cli.py/2)

    case cli.(["fit-coupon", "--image", photo], timeout: @read_timeout) do
      {:ok, %{"refused" => message}} when is_binary(message) ->
        {:error, String.replace(message, Path.basename(photo), name)}

      {:ok, done} ->
        coupon_readings(done)

      {:error, message} ->
        Logger.warning("clay-py fit-coupon failed: #{message}")
        {:error, :unreadable}
    end
  end

  defp coupon_readings(done) do
    case {label(done["slip"]), done["press"] && label(done["press"])} do
      {slip, press} when is_float(slip) and press != :error ->
        {:ok, %{"slip" => label_value(slip), "press" => label_value(press)}}

      _ ->
        Logger.warning(
          "clay-py fit-coupon read labels the coupon hasn't: #{inspect(Map.take(done, ~w(slip press)))}"
        )

        {:error, :unreadable}
    end
  end

  @doc ~S(A hole label as a form value: `0.1` is `"0.10"`, and none is `""`.)
  @spec label_value(float() | nil) :: String.t()
  def label_value(nil), do: ""
  def label_value(label), do: :erlang.float_to_binary(label, decimals: 2)

  defp label(value) when is_number(value),
    do: Enum.find(@labels, :error, &(abs(&1 - value) < 1.0e-6))

  defp label(_value), do: :error

  # An untried press keeps the press saved before, and whether it was tried.
  # The coupon replaces whatever plugin run explained the old values.
  defp readings(current, slip, press) do
    tried =
      if press || "press" in tried(current), do: ["slip", "press"], else: ["slip"]

    %{"slip" => slip, "note" => "Fit coupon", "run" => nil, "tried" => tried}
    |> then(&if press, do: Map.put(&1, "press", press), else: &1)
  end

  @doc """
  The fit keys read off a print for a saved `fit`. A fit saved by the tolerance
  plugin predates the list and counts as fully measured.
  """
  @spec tried(map()) :: [String.t()]
  def tried(%{"tried" => tried}) when is_list(tried), do: tried
  def tried(%{"source" => "measured"}), do: ["slip", "press"]
  def tried(_fit), do: []

  @doc "The tenant's measured fit profiles, newest first."
  @spec profiles(Scope.t()) :: [profile()]
  def profiles(%Scope{} = scope) do
    for {key, %{}} <- Settings.preferences(scope)["fits"] || %{},
        [printer_id, material] <- [String.split(key, "/", parts: 2)],
        printer = Settings.printer(scope, printer_id) do
      %{
        printer: printer_id,
        printer_title: printer["title"],
        material: material,
        material_title: material_title(material),
        fit: Settings.fit(scope, printer_id, material)
      }
    end
    |> Enum.sort_by(&(&1.fit["measured_at"] || ""), :desc)
  end

  @doc "Whether the tenant has measured any fit yet."
  @spec calibrated?(Scope.t()) :: boolean()
  def calibrated?(%Scope{} = scope), do: profiles(scope) != []

  defp printer(scope, id) do
    case Settings.printer(scope, blank(id)) do
      nil -> {:error, "Pick one of your printers"}
      printer -> {:ok, printer}
    end
  end

  defp material(printer, id) do
    if Map.has_key?(printer["filaments"], id),
      do: {:ok, id},
      else: {:error, "Pick the material you printed the coupon in"}
  end

  defp optional_reading(value) do
    case blank(value) do
      nil -> {:ok, nil}
      value -> reading(value, "Pick a hole label for the press fit")
    end
  end

  defp reading(value, message) do
    with value when is_binary(value) <- blank(value),
         {number, ""} <- Float.parse(value),
         label when not is_nil(label) <- Enum.find(@labels, &(abs(&1 - number) < 1.0e-6)) do
      {:ok, label}
    else
      _ -> {:error, message}
    end
  end

  defp in_order(press, slip) when is_number(press) and press > slip,
    do: {:error, "The press fit can't be looser than the slide fit. Check both readings."}

  defp in_order(_press, _slip), do: :ok

  defp blank(value) when value in [nil, ""], do: nil
  defp blank(value), do: value
end
