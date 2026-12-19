defmodule ClayWeb.UI.ActivityTest do
  use ClayWeb.UICase, async: true
  @moduletag area: :ui

  test "the pill shows its state, phrase, meta and action" do
    assigns = %{}

    html =
      rendered_to_string(~H"""
      <.activity_pill id="job-render" label="Rendering" value={0.5} meta="50%" more={2}>
        <:action><.button id="cancel-job-render">Cancel</.button></:action>
      </.activity_pill>
      """)

    assert attr_of(html, "#job-render", "role") == "status"
    assert attr_of(html, "#job-render", "data-state") == "working"
    assert attr_of(html, "#job-render [role=progressbar]", "aria-valuenow") == "50"
    assert [_] = find(html, "#job-render .k-pill-action #cancel-job-render")
    assert html |> find(".k-pill-more") |> Enum.map(&LazyHTML.text/1) == ["+2"]
  end

  @tag spec: "clay.studio_feedback.bounded_updates"
  test "a working line opens by default with live tool call details; a done line stays closed" do
    assigns = %{}

    html =
      rendered_to_string(~H"""
      <.activity_line id="t1" state="working" label="Checking fit" since={1_700_000_000_000}>
        <:step call_id="c1" tool="render" preview="base" label="Rendered" meta="3 s" />
        <:step
          call_id="c2"
          tool="measure"
          preview="lid · base"
          state="now"
          label="Checking fit"
          since={1_700_000_003_000}
          elapsed_id="c2-elapsed"
        />
      </.activity_line>
      <.activity_line id="t2" state="done" label="Worked for 41 s">
        <:step label="Rendered" meta="3 s" />
      </.activity_line>
      <.activity_line id="t3" state="done" label="Worked for 12 s" />
      """)

    assert [_] = find(html, "details#t1[open] summary")
    assert length(find(html, "#t1 .k-step")) == 2
    assert attr_of(html, "#t1 .k-step[data-call-id=c2]", "data-state") == "now"
    assert [_, _] = find(html, "#t1 .k-step-tool")
    assert [_, _] = find(html, "#t1 .k-step-preview")
    assert attr_of(html, "#c2-elapsed", "phx-hook") == "ClayWeb.UI.Activity.Elapsed"
    assert attr_of(html, "#t1-meta", "phx-hook") == "ClayWeb.UI.Activity.Elapsed"
    assert attr_of(html, "#t1-meta", "data-since") == "1700000000000"
    assert [_] = find(html, "details#t2:not([open]) summary")
    assert [_] = find(html, "div#t3[data-state=done]")

    direct =
      Phoenix.LiveViewTest.render_component(&ClayWeb.UI.Activity.activity_line/1,
        id: "t4",
        state: "working",
        label: "Checking fit",
        step: [%{label: "Measured", state: "now", call_id: "c4", tool: "measure"}]
      )

    assert [_] = find(direct, "details#t4[open] .k-step[data-call-id=c4]")
  end
end
