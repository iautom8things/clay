# Uploads

Uploads are unrestricted multi-file workflows across every upload surface, on the
dev service and in packaged Clay Local.

```yaml spec-meta
id: clay.uploads
kind: workflow
status: active
summary: Unrestricted multi-file uploads.
surface:
  - lib/clay/uploads.ex
  - lib/clay/pipeline.ex
  - lib/clay_web/live/chat/composer.ex
  - lib/clay_web/live/project/live/media.ex
  - lib/clay_web/live/project/live/held_request.ex
  - lib/clay_web/live/project/media_panel.ex
  - lib/clay_web/live/trace_components.ex
  - lib/clay_web/live/texture_components.ex
  - lib/clay_web/live/fit_live.ex
  - lib/clay_web/live/projects_live.ex
decisions:
  - clay.decision.unrestricted_local_uploads
```

```yaml spec-requirements
- id: clay.uploads.local_unrestricted
  priority: must
  statement: >-
    Beyond a runaway ceiling, Clay must set no file-count or byte-size limit on the
    Make bar, Chat composer, Media, Add mesh/import object, Compare, Trace photo, Texture and
    Calibration coupon upload surfaces. Plug.Parsers must accept the same body
    size on non-LiveView routes. Config must register the .scad MIME type
    (text/x-openscad), and uploaded .scad files must stay inert in .clay/media
    until imported or used by an agent.
- id: clay.uploads.batch_and_queues
  priority: must
  statement: >-
    Multi-file upload batches must store every file with a collision-proof
    destination filename, preserve all uploaded files, images, videos and meshes
    through Clay.Pipeline and Compare (without rejecting non-image project files
    in Compare), import multi-mesh/3MF/STEP/SCAD/reference batches cleanly with a
    single scene render after batch import finishes, provide explicit
    phx-drop-target drag-and-drop on the Chat composer, list every uploaded
    non-photo file individually in the Media tab with a clean display filename
    via ClayWeb.Project.MediaPanel.display_media_name/1 (stripping leading
    numeric/hex storage prefixes while keeping the full relative path in title
    and phx-value-path), type/size, and Use/Remove actions alongside the
    reference mesh and photos, allow
    multi-photo queues with active working image selection in Trace,
    Texture and Calibration coupon, and cancel rejected entries so a rejected
    file never stalls auto-submission of remaining valid files.
- id: clay.uploads.photos_heic
  priority: must
  statement: >-
    Files dropped anywhere on the project page, the stage included, must join
    the Chat composer's attachments unless they land on a drop target of their
    own, and the composer must open Talk when it was hidden. The composer and
    the Make bar must treat a .heic or .heif file as a photo by its extension
    when the browser gives it no MIME type, and must never show a HEIC preview
    the browser can't draw. In owner-local mode a HEIC or HEIF composer
    attachment must become a JPEG in .clay/media as soon as it is up, for its
    chip and the agent, keep the original under .clay/media/originals, and
    still count toward a handed-off send.
- id: clay.uploads.attachments_visible
  priority: must
  statement: >-
    The Chat composer must keep its attachments countable: chips wrap instead of
    scrolling sideways, a photo shows as its thumbnail alone, and past two rows
    (more than 8) it shows 7 and a "+N more" chip that expands to all of them.
    Every attachment stays removable.
- id: clay.uploads.first_message_kept
  priority: must
  statement: >-
    A first message sent from the Make bar with files must be saved with its
    project before the page navigates, and must stay saved until it is sent. A
    reload must show its text in the composer, unsent, and say which files
    didn't arrive. An upload with no progress for 20 seconds must say so and
    offer Try again and Send without it, and must still send if it recovers. The
    message must go out at most once across reloads, reconnects, other tabs and
    late uploads, and a refused send must keep it.
```

```yaml spec-scenarios
- id: clay.uploads.scenario.local_large_batch
  covers:
    - clay.uploads.local_unrestricted
    - clay.uploads.batch_and_queues
  given:
    - Clay runs in owner-local mode.
  when:
    - A user attaches or drops 25+ files including duplicate filenames, .scad, .3mf, .step and reference files across Make bar, Chat, Media, Add mesh and Compare.
  then:
    - Every file is accepted without hitting count, byte or rate limits.
    - Duplicate filenames get distinct stored paths and .scad stays inert under .clay/media.
- id: clay.uploads.scenario.rejected_entry_non_stall_and_queues
  covers:
    - clay.uploads.batch_and_queues
  given:
    - A handed-off upload batch contains a rejected entry beside valid files, or multiple photos are dropped into Trace, Texture or Calibration coupon.
  when:
    - The valid files finish uploading or the user picks another queued photo.
  then:
    - Rejected entries are cancelled with error feedback and the remaining valid files auto-submit.
    - Queued photos remain selectable so the user can switch the active working image.
- id: clay.uploads.scenario.first_message_stall
  covers:
    - clay.uploads.first_message_kept
  given:
    - A project was just made from the Make bar with text and a photo.
  when:
    - The upload stalls, or the page reloads before it finishes.
  then:
    - The text is in the composer, a notice names the photo, and nothing was sent.
    - Try again or Send without it sends the message once.
```

```yaml spec-verification
- kind: tagged_tests
  covers:
    - clay.uploads.local_unrestricted
    - clay.uploads.batch_and_queues
    - clay.uploads.photos_heic
    - clay.uploads.attachments_visible
    - clay.uploads.first_message_kept
```
