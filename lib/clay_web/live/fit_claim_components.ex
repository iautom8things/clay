defmodule ClayWeb.FitClaimComponents do
  @moduledoc """
  Fit or it's free (`Clay.FitClaims`) in the project: a part's row in the
  Objects inspector, and the sheet that takes the photo of the printed part
  on the Clay mat. Every event goes to `ClayWeb.ProjectLive`. Hosted turns
  are metered, so the fix is on us: the change that settles the claim comes
  back from fit credit. Local turns run on the user's own agent CLI and settle
  it for nothing, so there the copy promises the fix and not credit.
  """

  use ClayWeb, :html

  alias Clay.Billing.Catalog
  alias ClayWeb.Project.SheetBar

  @doc "A part's claim: none yet, open, or settled by a revision."
  attr :id, :string, required: true, doc: "the part's object id"
  attr :claim, :any, default: nil, doc: "its `Clay.FitClaims.Claim`, if any"

  def claim_row(%{claim: nil} = assigns) do
    assigns = assign_new(assigns, :hosted, &Clay.Hosted.enabled?/0)

    ~H"""
    <.list_row
      id={"fit-claim-#{@id}"}
      icon="hero-camera"
      icon_tone="tint"
      title="Printed and didn't fit?"
      subtitle={
        if @hosted,
          do: "The fix is on us. Claim it with a photo on the mat",
          else: "Claim the fix with a photo on the mat"
      }
      chevron
      phx-click={show_sheet("fit-claim-sheet") |> JS.push("fit_claim_open", value: %{id: @id})}
    />
    """
  end

  def claim_row(%{claim: %{settled_at: nil}} = assigns) do
    ~H"""
    <.list_row
      id={"fit-claim-#{@id}"}
      icon="hero-camera"
      icon_tone="tint"
      title="Fit claim open"
      subtitle="The next change to this part alone settles it"
    >
      <:trailing>
        <.button
          id={"fit-claim-describe-#{@id}"}
          size="sm"
          phx-click="fit_claim_describe"
          phx-value-id={@id}
        >
          Describe fix
        </.button>
      </:trailing>
    </.list_row>
    """
  end

  def claim_row(assigns) do
    ~H"""
    <.list_row
      id={"fit-claim-#{@id}"}
      icon="hero-check-badge"
      icon_tone="pass"
      title="Fit claim settled"
      subtitle={settled_line(@claim)}
    />
    """
  end

  defp settled_line(claim) do
    [
      Decimal.compare(claim.credits, 0) == :gt &&
        "#{Catalog.quantity(Decimal.round(claim.credits, 2))} back",
      claim.revision && "Fixed in version #{claim.revision}"
    ]
    |> Enum.filter(& &1)
    |> Enum.join(" · ")
  end

  @doc "The sheet that opens a claim on `claim.part` with a photo on the mat."
  attr :claim, :map,
    default: nil,
    doc:
      "%{part: id, name:, checking: bool, error: msg, photos: list, active_photo: path} while open"

  attr :project, :any, default: nil
  attr :upload, :any, required: true, doc: "the :fit_photo upload"
  attr :mats, :map, default: nil, doc: "paper => PDF url; nil while they're made"

  def claim_sheet(assigns) do
    assigns = assign_new(assigns, :hosted, &Clay.Hosted.enabled?/0)

    ~H"""
    <.sheet
      id="fit-claim-sheet"
      show={@claim != nil}
      title="Didn't fit?"
      detents={[:large]}
      on_close={SheetBar.on_close()}
    >
      <:header><SheetBar.sheet_bar sheet="fit-claim-sheet" title="Didn't fit?" /></:header>
      <div :if={@claim} id="fit-claim-card" class="space-y-6 pt-1">
        <.group
          header={"Claim the fix for #{@claim.name}"}
          footer={
            if @hosted,
              do:
                "One claim per part. The fix is on us: the credits for the change come back from your fit credit.",
              else: "One claim per part. A change made with your own agent CLI gives no credit back."
          }
        >
          <.list_row
            icon="hero-printer"
            title="Print the mat at 100%"
            subtitle="Letter or A4, no scaling"
          />
          <.list_row
            icon="hero-camera"
            title={"Lay #{@claim.name} on the mat"}
            subtitle="Flat, inside the markers, from straight above"
          />
          <.list_row
            icon="hero-chat-bubble-left-right"
            title="Tell Clay what didn't fit"
            subtitle={"The next change to #{@claim.name} alone settles the claim"}
          />
          <.list_row
            :for={{paper, label} <- [{"letter", "Letter"}, {"a4", "A4"}]}
            :if={@mats && @mats[paper]}
            id={"fit-mat-#{paper}"}
            icon="hero-arrow-down-tray"
            title={"Download the #{label} mat"}
            href={@mats[paper]}
            download
            chevron
          />
        </.group>

        <.notice :if={@claim.error} id="fit-claim-error" tone="fail" title="No claim yet">
          <span class="whitespace-pre-wrap break-words">{@claim.error}</span>
        </.notice>

        <.group :if={@claim.checking} id="fit-claim-checking">
          <.list_row title="Checking the photo" subtitle="Finding the mat's markers">
            <:leading><.ring size="md" label="Checking the photo" /></:leading>
          </.list_row>
        </.group>

        <.form
          :if={!@claim.checking or !@hosted}
          for={%{}}
          id="fit-claim-upload"
          phx-change="validate_media"
          phx-submit="validate_media"
        >
          <label class="drop-tile" phx-drop-target={@upload.ref}>
            <span class="drop-tile-glyph"><.glyph name="hero-camera" class="size-7" /></span>
            <span class="text-headline">
              {if @claim.error, do: "Try another photo", else: "Take a photo on the mat"}
            </span>
            <span class="text-footnote text-label-2">
              {if @hosted,
                do: "The whole mat in view, the part on it",
                else: "The whole mat in view. Drop one or multiple photos to queue and pick from."}
            </span>
            <.live_file_input upload={@upload} class="sr-only" />
          </label>
        </.form>
        <.group
          :if={(@claim[:photos] || []) != []}
          id="fit-claim-photo-queue"
          header="Uploaded photos"
        >
          <.list_row
            :for={path <- @claim[:photos] || []}
            title={Path.basename(path)}
            subtitle={if @claim[:active_photo] == path, do: "Active working photo", else: "Queued"}
          >
            <:leading :if={@project}>
              <img
                src={Clay.Project.url(@project, Path.expand(path, @project.dir))}
                alt=""
                class="size-10 rounded object-cover"
              />
            </:leading>
            <:trailing>
              <.button
                :if={@claim[:active_photo] != path and !@claim.checking}
                size="sm"
                variant="tinted"
                phx-click="fit_claim_pick_photo"
                phx-value-path={path}
              >
                Use
              </.button>
              <.badge :if={@claim[:active_photo] == path} tone="pass">Active</.badge>
              <.icon_button
                icon="hero-x-mark-mini"
                label={"Remove #{Path.basename(path)}"}
                size="sm"
                tooltip={false}
                phx-click="fit_claim_remove_photo"
                phx-value-path={path}
              />
            </:trailing>
          </.list_row>
        </.group>
        <.group :if={@upload.entries != []}>
          <.list_row
            :for={entry <- @upload.entries}
            title={entry.client_name}
            subtitle={
              case upload_errors(@upload, entry) do
                [err | _] -> upload_error(err)
                [] -> "Uploading, #{entry.progress}%"
              end
            }
          >
            <:leading>
              <.ring
                :if={upload_errors(@upload, entry) == []}
                value={entry.progress / 100}
                size="md"
                label={"Uploading #{entry.client_name}"}
              />
              <.glyph
                :if={upload_errors(@upload, entry) != []}
                name="hero-exclamation-circle"
                class="size-5 text-fail-text"
              />
            </:leading>
            <:trailing>
              <.icon_button
                icon="hero-x-mark-mini"
                label={"Cancel #{entry.client_name}"}
                size="sm"
                tooltip={false}
                phx-click="cancel_upload"
                phx-value-ref={entry.ref}
                phx-value-name="fit_photo"
              />
            </:trailing>
          </.list_row>
        </.group>
        <.notice
          :for={
            err <-
              upload_errors(@upload) ++ Enum.flat_map(@upload.entries, &upload_errors(@upload, &1))
          }
          tone="fail"
        >
          {upload_error(err)}
        </.notice>
      </div>
    </.sheet>
    """
  end

  defp upload_error(:too_large), do: "That photo is too large."
  defp upload_error(:not_accepted), do: "Clay reads JPEG, PNG and HEIC photos."
  defp upload_error(:too_many_files), do: "One photo at a time."
  defp upload_error(err), do: "The upload failed (#{inspect(err)})."
end
