defmodule ClayWeb.Design.ChatExamples do
  @moduledoc """
  The chat's section of the `/design` catalog (owner: the chat builder):
  messages, the activity line per turn, question cards, result cards, screening
  cards and the composer (DESIGN.md 5.7), drawn by the real components from
  sample entries. Pictures come from `priv/static/images/kiln/`.
  """
  use ClayWeb, :html

  alias ClayWeb.ChatComponents
  alias ClayWeb.Chat.{Cards, Composer, Pad, Question, Turn}

  @catalog %{static: "/images/kiln/"}
  @names %{"stand" => "Stand", "plaque" => "Plaque", "knob" => "Knob"}

  @doc "Renders the chat examples."
  def examples(assigns) do
    now = DateTime.utc_now()
    at = fn secs -> now |> DateTime.add(secs) |> DateTime.to_iso8601() end

    tool = fn id, name, summary, secs ->
      %{"kind" => "tool", "id" => id, "name" => name, "summary" => summary, "at" => at.(secs)}
    end

    done =
      [
        tool.("t1", "Read", "trophy.scad", -60),
        tool.("t2", "set_params", "plaque · depth = 2", -55),
        tool.("t3", "render", "plaque", -52),
        tool.("t4", "check_fit", "", -30),
        tool.("t5", "printability", "plaque", -24)
      ]
      |> Turn.group()
      |> hd()
      |> Map.merge(%{"since" => at.(-62), "ended" => at.(-21)})

    working =
      [
        tool.("w1", "Read", "trophy.scad", -18),
        tool.("w2", "set_params", "stand · height = 95", -17),
        tool.("w3", "render", "stand", -16)
      ]
      |> Turn.group(running: true)
      |> hd()
      |> Map.put("since", at.(-18))

    working =
      Enum.reduce(1..8, working, fn n, turn ->
        Turn.add(turn, %{
          "kind" => "pad_item",
          "id" => "demo-pad-#{n}",
          "at" => at.(-8 + n),
          "source" => "look",
          "summary" => "",
          "pictures" => if(n == 7, do: [], else: ["t_trophy.png"]),
          "note" => %{6 => "decision", 7 => "measurement"}[n],
          "text" =>
            %{6 => "Base and lid print open flat", 7 => "Wall: 2 mm, with room for the lid"}[n],
          "check" => if(n == 8, do: %{"tone" => "warn", "label" => "3 print issues"})
        })
      end)

    working =
      Turn.add(working, %{
        "kind" => "pad_item",
        "id" => "demo-pad-missing",
        "at" => at.(0),
        "source" => "look",
        "pictures" => []
      })

    done = Map.put(done, "pad", working["pad"])

    options = %{
      "kind" => "pad_item",
      "id" => "demo-draft-options",
      "at" => at.(-1),
      "source" => "variants",
      "area_id" => "sliding",
      "area_name" => "Sliding lid",
      "pictures" => ["t_trophy.png", "t_knob.png", "t_trophy.png"],
      "options" => [
        %{"label" => "Thin", "values" => %{"wall" => 1.6}, "picture" => 0},
        %{"label" => "Medium", "values" => %{"wall" => 2}, "picture" => 1},
        %{"label" => "Thick", "values" => %{"wall" => 2.4}, "picture" => 2}
      ]
    }

    drafts =
      for n <- 1..6 do
        %{
          "kind" => "pad_item",
          "id" => "demo-draft-#{n}",
          "at" => at.(-8 + n),
          "source" => "look",
          "area_id" => if(rem(n, 2) == 1, do: "hinged", else: "sliding"),
          "area_name" => if(rem(n, 2) == 1, do: "Hinged lid", else: "Sliding lid"),
          "pictures" => if(n == 6, do: [], else: ["t_trophy.png"]),
          "note" => if(n == 6, do: "measurement"),
          "text" => if(n == 6, do: "Wall: 2 mm")
        }
      end

    [drafts] = Turn.group(drafts ++ [options], running: true)
    drafts_done = drafts |> Turn.close() |> Map.put("id", "demo-drafts-done")

    partial_options = %{
      options
      | "id" => "demo-partial-options",
        "options" => [
          hd(options["options"]),
          %{
            "label" => "Medium",
            "values" => %{"wall" => 2},
            "error" => "This option did not render."
          },
          %{"label" => "Thick", "values" => %{"wall" => 2.4}, "picture" => 4}
        ]
    }

    drawing = Turn.new(tool.("demo-drawing", "draw_sheet", "", -6), at.(-7))
    drawn = Turn.new(tool.("demo-drawn", "draw_sheet", "", -12), at.(-13)) |> Turn.close(at.(-10))

    question = %{
      "id" => "q1",
      "text" => "Fuse the letters and shield into the plaque?",
      "options" => [
        %{
          "label" => "One plaque",
          "detail" => "4 colours in one print",
          "image" => "q_fused.png"
        },
        %{
          "label" => "Keep them loose",
          "detail" => "Glue them on after",
          "image" => "t_trophy.png"
        }
      ]
    }

    text_question = %{
      "id" => "q2",
      "text" => "Which printer?",
      "options" => [
        %{"label" => "X1C", "detail" => "0.4 mm nozzle, AMS"},
        %{"label" => "A1 mini", "detail" => "180 mm bed"},
        "Not yet"
      ]
    }

    assigns =
      assign(assigns,
        catalog: @catalog,
        names: @names,
        done: done,
        working: working,
        drawing: drawing,
        drawn: drawn,
        drafts: drafts,
        drafts_done: drafts_done,
        partial_options: partial_options,
        thinking_since: at.(-3),
        comments:
          for(
            state <- ~w(waiting received next dropped),
            do: %{
              "kind" => "pad_comment",
              "id" => "demo-comment-#{state}",
              "text" => "Make the walls 2 mm instead.",
              "label" => if(state == "next", do: nil, else: "Wall: 1.6 mm"),
              "state" => state
            }
          ),
        question: question,
        text_question: text_question,
        picked: ChatComponents.answered(question, "One plaque"),
        typed: ChatComponents.answered(%{text_question | "id" => "q3"}, "The P1S, please"),
        skipped: %{text_question | "id" => "q4"},
        files: %{
          "kind" => "files",
          "id" => "f1",
          "title" => "Print files for the trophy",
          "text" => "3 plates, 2 h 26 min, 52 g PLA, sliced in Bambu Studio",
          "image" => "plate_1.png",
          "files" => [%{"label" => "3MF", "path" => "plate_1.png"}],
          "open" => "export"
        },
        plugin: %{
          "kind" => "plugin",
          "run" => "demo",
          "plugin" => "texture",
          "title" => "Surface texture",
          "status" => "ok",
          "objects" => ["knob"],
          "summary" => "A diamond knurl 0.6 mm deep on the outer wall.",
          "params" => [["Pattern", "knurl"], ["Settings", ~s({"enable_support":"0"})]],
          "image" => "t_knob.png",
          "before" => 3,
          "revision" => 4,
          "warnings" => []
        },
        failed: %{
          "kind" => "plugin",
          "run" => "demo2",
          "plugin" => "split",
          "title" => "Split",
          "status" => "error",
          "objects" => ["stand"],
          "message" => "The cut plane misses the stand."
        },
        revision: %{
          "kind" => "revision",
          "id" => "revision-14",
          "n" => 14,
          "before" => 13,
          "thumb_url" => nil,
          "latest" => true
        },
        offer: %{
          "kind" => "template",
          "id" => "offer-demo",
          "template" => "gridfinity_bin",
          "title" => "Gridfinity bin",
          "description" =>
            "A standard gridfinity bin, solid with a snug pocket for each tool it holds.",
          "image" => "gridfinity_bin.png"
        },
        screenings: [
          {"block", ["prohibited_weapons"], "open"},
          {"block", ["injection_attempt"], "open"},
          {"hold", [], "open"},
          {"block", ["sexual_content_involving_minors"], "open"},
          {"block", ["prohibited_weapons"], "requested"},
          {"block", ["injection_attempt"], "released"},
          {"block", ["prohibited_weapons"], "reviewed"}
        ],
        gateway_screenings: [
          {"block", ["injection_attempt"], "open"},
          {"hold", [], "open"},
          {"block", ["sexual_content_involving_minors"], "open"},
          {"block", ["prohibited_weapons"], "requested"},
          {"hold", [], "released"},
          {"block", ["non_cad_use"], "reviewed"}
        ],
        form: to_form(%{"text" => ""})
      )

    ~H"""
    <div class="grid gap-10 lg:grid-cols-2">
      <.example
        title="Comments on working material"
        note="A comment keeps its place below the activity line. When it goes out as a message, its user bubble takes its place."
      >
        <ChatComponents.entry :for={comment <- @comments} entry={comment} project={@catalog} />
      </.example>

      <.example title="Messages" note="Your bubble, Claude's prose, a status, a note from Clay.">
        <ChatComponents.entry
          entry={%{"kind" => "user", "text" => "Can the plaque sit deeper in the stand?"}}
          project={@catalog}
        />
        <ChatComponents.entry
          entry={
            %{
              "kind" => "assistant",
              "text" =>
                "Done. The plaque now sits **2 mm deeper**, and all nine parts still print as they are."
            }
          }
          project={@catalog}
        />
        <ChatComponents.entry
          entry={%{"kind" => "status", "text" => "Switched the agent to codex."}}
          project={@catalog}
        />
        <ChatComponents.entry
          entry={
            %{
              "kind" => "note",
              "text" => "Clay asked Claude to check two things before finishing",
              "items" => ["Render the stand", "Check the fit"]
            }
          }
          project={@catalog}
        />
      </.example>

      <.example
        title="The agent's turn"
        note="Thinking from the first second, the current step, then a summary. Tap to see the steps; Show log is level 3."
      >
        <Turn.thinking id="chat-demo-thinking" since={@thinking_since} />
        <Turn.line turn={@working} names={@names} project={@catalog} />
        <Turn.line turn={@done} names={@names} />
      </.example>

      <.example
        title="Drafts in the drafting area"
        note="Letters fit on a small tile. The legend names each draft. One wider tile keeps a set of options together, and the completed row counts drafts too."
      >
        <Turn.line turn={@drafts} project={@catalog} />
        <Turn.line turn={@drafts_done} project={@catalog} />
      </.example>

      <.example
        title="A set of options"
        note="Each picture names its values. A failed render keeps its label and reason; a picture no longer kept shows a muted glyph."
      >
        <Pad.options item={@partial_options} project={@catalog} />
      </.example>

      <.example
        title="Drawing a new design"
        note="The activity phrases while drawing a sheet and after it finishes."
      >
        <Turn.line turn={@drawing} />
        <Turn.line turn={@drawn} />
      </.example>

      <.example
        title="Open question"
        note="Pinned above the composer. Pictures in a row that snaps; text options as rows."
      >
        <Question.open_question question={@question} project={@catalog} />
      </.example>

      <.example
        title="Answered questions"
        note="Picked, answered in your own words, and replaced before an answer."
      >
        <Question.answered question={@picked} project={@catalog} />
        <Question.answered question={@typed} project={@catalog} />
        <Question.answered question={@skipped} project={@catalog} />
      </.example>

      <.example title="Print files" note="One card: the plates, three facts, Download and Open Print.">
        <Cards.files_card entry={@files} project={@catalog} />
      </.example>

      <.example
        title="Plugin runs"
        note="A verb headline, the picture, Undo and Details; settings in words."
      >
        <Cards.plugin_card entry={@plugin} project={@catalog} names={@names} />
        <Cards.plugin_card entry={@failed} project={@catalog} names={@names} />
      </.example>

      <.example title="A turn's version" note="Show opens History on it; Undo only on the newest.">
        <Cards.revision_card entry={@revision} />
      </.example>

      <.example
        title="Template offer"
        note="A template can make it, so no AI turn yet. Settled once something is said after it."
      >
        <Cards.template_card entry={@offer} />
        <Cards.template_card entry={Map.merge(@offer, %{"id" => "offer-settled", "settled" => true})} />
      </.example>

      <.example
        title="Render error"
        note="In words, with Ask Claude to fix it; the log is one tap away."
      >
        <Cards.render_error
          error="plaque: ERROR: Parser error in file trophy.scad, line 42: syntax error"
          names={@names}
        />
        <Cards.render_log_sheet error="plaque: ERROR: Parser error in file trophy.scad, line 42: syntax error" />
      </.example>

      <.example
        title="Screening"
        note="A stopped request: why, and Ask for a review (none for a minors flag). Then requested, cleared, or reviewed and not sent on."
      >
        <ChatComponents.entry
          :for={{{action, flagged, review}, n} <- Enum.with_index(@screenings, 9001)}
          entry={
            %{
              "kind" => "screening",
              "decision" => n,
              "action" => action,
              "flagged" => flagged,
              "review" => review
            }
          }
          project={@catalog}
        />
      </.example>

      <.example
        title="Gateway screening"
        note="Clay's own work stopped partway through and its session paused. The same review states; a release reopens the session."
      >
        <ChatComponents.entry
          :for={{{action, flagged, review}, n} <- Enum.with_index(@gateway_screenings, 9101)}
          entry={
            %{
              "kind" => "screening",
              "source" => "gateway",
              "decision" => n,
              "action" => action,
              "flagged" => flagged,
              "review" => review
            }
          }
          project={@catalog}
        />
      </.example>

      <.example
        title="Suggestions and composer"
        note="Up to three suggestions, hidden while you type. Stop while Claude works."
      >
        <Composer.suggestions suggestions={
          Composer.suggestions_for(%{objects: [], photos: 0, reference?: false, params?: false})
        } />
        <Composer.composer
          id="chat-demo-composer"
          form={@form}
          project={@catalog}
          placeholder="Ask for a change"
        />
        <Composer.composer
          id="chat-demo-composer-running"
          form={@form}
          project={@catalog}
          running
          placeholder="Ask for another change"
        />
      </.example>
    </div>
    """
  end

  attr :title, :string, required: true
  attr :note, :string, default: nil
  slot :inner_block, required: true

  defp example(assigns) do
    ~H"""
    <div class="space-y-3 min-w-0">
      <div>
        <h3 class="text-headline">{@title}</h3>
        <p :if={@note} class="text-footnote text-label-2">{@note}</p>
      </div>
      <div class="flex flex-col gap-3.5 rounded-panel bg-surface p-4 min-w-0 overflow-x-auto">
        {render_slot(@inner_block)}
      </div>
    </div>
    """
  end
end
