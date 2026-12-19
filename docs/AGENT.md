# The in-app agent's conversation contract

This doc is the contract for Clay's in-app agent: Claude Code, Codex, or the optional Antigravity ACP agent over MCP.
It covers how each backend runs a turn, how the agent talks with a person on a phone, and how drafts, notes and questions work.
It is for contributors who work on the agent, its prompt or its tools.
If code and this file disagree, fix one of them in the same change.

## Tool dependencies

Tool calls must respect their dependencies. A new `add_object` needs `role` and `source`,
including when `code` supplies the SCAD text. For example, use
`source: {type: "scad", file: "part.scad"}`. Wait for that call to succeed before
asking `variants` or another tool to use its id. When `retained_by` names a joint, that joint must already exist and have
the same `a` part. The values `gravity`, `friction` and `none` remain valid. A joint that holds a separate latch does
not directly retain the lid.

## Backend and sessions

The agent can rewrite any file in its project, `.clay/project.json` included.
So the backend (`claude`, `codex`, or `antigravity`) and each backend's session ID live on the
project's Postgres row, and only the header's switch or an eval run changes
them. A Codex agent that writes `"agent_backend": "claude"` into the file
stays on Codex. A session ID that isn't plain letters, digits and `_.:-` is
dropped and that backend starts a fresh conversation, since the ID becomes a
CLI argument. A project from before those columns adopts the file's values
the first time Clay loads it, before any turn runs in it.

Model and effort choices also live on the Postgres row, in `agent_settings`,
keyed by backend. The Agent menu opens Model and effort. Default clears the
choice and lets the CLI choose. Each backend keeps its own settings when a
person switches apps. A change during a turn applies to the next turn.
Hosted offers no picker and ignores these settings.

The model form ignores automatic recovery after a rejoin. Repeating the
current model preserves effort and writes no setting or status. Repeating the
selected effort also writes nothing. A change refreshes the settings in every
open tab for that project.

`Clay.Agent.Catalog` reads the Codex model list through `codex app-server`.
Clay caches the account, rate limits and model list per `CODEX_HOME` for three
minutes and refreshes them in the background after each Codex turn. Page loads
and turns use the last cached result, or the fixed model fallback while the first
probe runs. A failed rate-limit read leaves the account and model list available.
Settings shows the account type and plan, or how to sign in.
Clay never reads Codex credentials. Packaged and hosted deployments keep their
existing paths.

New and resumed turns pass model and effort to each CLI. Eval overrides still
win: `:claude_model` replaces the project's model and leaves effort to Claude;
`:codex_config` replaces the matching Codex settings. The narrator and namer
keep their small models.

A resumed local Claude turn with no chosen model sends `--model default`.
This clears the model remembered by the conversation. Hosted commands keep
their existing flags.

Every Claude turn, proposal and eval loads the person's settings files, as
their own runs do (settingSources user, project and local on `:sdk`; no
`--setting-sources` or `--strict-mcp-config` on `:cli`). Their hooks,
CLAUDE.md, plugins, skills, permission rules, MCP servers and auto memory reach
Clay's agent, beside Clay's MCP server. Clay's own `--settings` (the sandbox)
and its `--append-system-prompt` apply on top. Every hook, plugin and skill in
those files runs or loads on each turn, so a turn with a large personal setup
starts slower and sends a larger prompt than an isolated launch would.

Within one conversation Claude Code records the system prompt, Clay's appended
text included, on the first request (`--system-prompt-snapshot`, on by default
in 2.1.319) and reuses it on every resume. Nothing in Clay's prompt or
reminders changes the cached prefix between turns, so consecutive turns only
write the new message to the prompt cache. Measured with Haiku 5.5 at low and a
one-line question, three turns in one project wrote 85,663, 7,395 and 750 cache
tokens. The first turn writes the whole prompt. The second rewrites the first
turn's messages once, which plain `claude -p` does too, without Clay. Each new
conversation (a new project, Reset or a proposal fork) writes about 22K tokens
once: Claude Code's section with the folder, date and memory path comes before
Clay's appended text, so that text can't be shared across projects.

Clay keeps `ENABLE_TOOL_SEARCH=false`, so all of its tool schemas go out on
every request and a one-line turn's prompt is about 85.7K tokens. With tool
search on it is about 36.3K. An eval of all 29 scenarios on Haiku 5.5 at low
(one run each) showed the cost: search on cut prompt tokens by 35% and turn
time by 20%, but made 87 tool errors against 46, because the agent called Clay
tools it hadn't loaded and guessed their arguments, and it passed none of the
three scenarios search off passed.

### Claude on the Agent SDK

`config :clay, :claude_transport` picks how a Claude turn runs. `:sdk`, the
default in `config/dev.exs` and so on Clay Local, runs
`priv/agent/claude_sdk/turn.mjs`, a small Node sidecar on the official Claude
Agent SDK (pinned at 0.3.318 by its lockfile; `make agent-sdk` installs it,
and `mix setup` and `bin/clay update` run that). The SDK drives the
person's own `claude`, found the same way as before (config `:claude`), and
none of the SDK's bundled binaries are installed. `:cli` runs `claude -p` as
before and stays as the fallback for one release. Hosted and packaged Clay
always use `:cli`.

The sidecar holds no turn logic. Clay writes JSON lines to its stdin: the SDK
options and the one user message, then `go` once the settings check passes,
answers to `canUseTool`, and `interrupt` on Stop. The sidecar writes every SDK
message to stdout unchanged, so `Clay.Agent.Claude` decodes both transports
with the same clauses. It adds three lines of its own: the settings the CLI
loaded, each question it asks Clay, and an error when the SDK throws. The
options are the `:cli` launch in SDK form: the person's settings files,
Clay's MCP server beside theirs, the bearer token taken from the environment,
Clay's instructions appended to Claude Code's own prompt, the model, the
effort Clay shows, the session to resume, and the sandbox. The environment is
the one `Claude.command/4` builds for both transports.

The person's permission rules answer before `canUseTool`, so an allow rule in
their settings could pass a write without asking Clay. The sidecar registers a
PreToolUse hook for Edit, Write, MultiEdit, NotebookEdit and Bash, which runs
before any rule. It asks Clay the same question `canUseTool` does, with the id
`hook:<tool_use_id>`. A refusal comes back as the hook's deny with Clay's
reason; an allowed call goes on to the person's rules and `canUseTool`, which
asks Clay again. Every other tool that asks is allowed: sub-agents, skills,
plan mode and the person's MCP tools run as in their own runs.

A turn ends when the process exits, not at the first result. A background
shell command keeps the CLI running after its reply, and its notification
starts another turn in the same process; nothing reaches Clay while it runs,
so the agent skips its quiet check while background tasks are listed and the
turn deadline still applies. The sidecar keeps the SDK's prompt open until a
result arrives with no background task listed and no notification waiting, or
until Stop. Only a notification that arrives after a result waits for a turn:
a foreground sub-agent's notification arrives inside the turn that started it. Otherwise the SDK would close the CLI's stdin at its first idle,
and the notification turn could neither ask before a write nor be stopped. Each result counts its own turn's tokens, so
Clay adds them up, and takes the cost and the models from the last one. A
subagent's lines show as tool activity only. A session Claude no longer has
fails the settings step with "No conversation found", and Clay drops it and
starts fresh, as on `:cli`. Without node or the installed SDK the turn fails
with the fix in words. `Clay.Eval.Turn` uses the same launcher
(`Clay.Agent.Launch`) and the same answers; proposals run through
`Clay.Agent`.

## Codex app-server turns

`config :clay, :codex_transport` selects `:app_server` or `:exec`. Dev uses
app-server. Hosted, packaged and test deployments retain exec. Set it to
`:exec` to roll back. App-server needs codex-cli 0.166.0 or later. A missing
or older CLI fails with repair steps instead of silently changing transports.
Naming and narration still use ephemeral exec calls.

Each turn starts one app-server under the existing Python supervisor. Clay
initializes as `Clay`, reads account and plan data, then starts or resumes a
thread. It sends the prompt, local image paths, model and effort in
`turn/start` only after Clay's required MCP server reports ready. The existing
`permissions.clay` profile protects Main. Clay omits the legacy `sandbox`
request field because that field clears the named profile in 0.166.0.
Approval policy stays `never`; unsupported server requests receive a JSON-RPC
error. Runtime errors use `codexErrorInfo`. Only a rejected `thread/resume`
uses the existing stale-session message check, because 0.166.0 gives missing
threads no structured code. Clay drops that saved ID and retries once fresh.

Exec and app-server share thread IDs and `CODEX_HOME`. An exec conversation
therefore resumes through app-server with its saved ID. Text deltas stream
into chat, and the thread response and reroute notifications name the model
that ran. `Codex.Turn.handle/2` is pure. Chat, Compare and saved eval replays
use that handler; Launch and the supervisor move bytes. The supervisor's argv
still names `codex`, so `bin/clay update` waits for these turns too.

Proposals load the person's hooks, plugins, Apps, notify commands and MCP
servers, as every turn does. The private temp folder and named permission
profile protect files outside the proposal. The profile opens the network
(`permissions.clay.network={enabled=true}`), as the person's own
`network_access` does in their runs. App-server has no exec-only ignore-config or
ignore-rules flags, so user config and execpolicy rules still load. Their
additional restrictions can refuse a command.

After completion, Clay reads the plan window once more, with a bounded wait,
then asks the supervisor to flush input and close the child's stdin. It keeps
reading through the normal process exit. An opt-in NUL control byte requests
EOF without parsing JSON. Deadline and grace signals remain fallbacks.

## Antigravity in the Mac development service

Open Settings → Antigravity. When `agy` is on PATH, Clay first checks its cached Google sign-in by opening an ACP session.
No model prompt runs in this check. A confirmed session makes setup read Ready. Later status checks only initialize the
runtime and read Clay's saved confirmation. Refresh models explicitly opens another session.

The default command is `agy acp --process-per-session`, with a private `--gemini-dir` under
`~/.clay/antigravity/profile` and a separate relative `--app-data-dir` name. These flags preserve the CLI's native
cached login. Clay never reads or copies its tokens. Default customizations load, as in the person's own agy runs. The
private Gemini folder holds Clay's strict-review settings, which send every tool call to Clay's draft rule, so it stays
private. Clay never links personal skills into it.

A dev server in a linked git checkout (where `.git` is a file) uses its own `tmp/antigravity` root, even with a workspace override. Clay Local keeps
`~/.clay/antigravity`. `CLAY_ANTIGRAVITY_ROOT` selects an explicit root. Native profile files and conversations stay
separate between these roots while agy can still use its native cached login.

The CLI route checks agy's existing sign-in. If it has expired, the page explains how to sign in with agy in Terminal
and check again. A broken agy start gets terminal repair advice. The registry installer remains a deliberate separate
choice. Disconnect, Sign out and Remove require confirmation that running Antigravity turns will stop and saved Antigravity
sessions will be cleared. An interrupted turn reports that Antigravity was signed out in Settings.

The separate-profile route installs Google's official ACP Registry runtime, pinned to 1.4.5 and its sha256.
Clay checks the archive before unpacking and proves initialize works without sign-in. That binary advertises HTTP MCP
without a process-per-session flag. Updates are manual. Hosted Clay and the packaged release never offer either route.

The separate profile offers personal Google sign-in or a Gemini API key. The page links Google's FAQ and states the
account suspension risk of third-party tools with personal sign-in. A key uses pay-per-token billing. The native process
owns its credentials through private GEMINI_HOME and file storage. Clay reads only its own method and session config,
and a key that the person explicitly entered. The key file has mode 0600 in a 0700 profile. Ambient Google credential
variables are removed from both routes. Disconnecting the CLI route leaves the terminal's sign-in intact. Signing out
of the separate runtime removes that profile and its key.

The dependency-free `priv/agent/acp_turn.exs` adapter names its ACP client Clay, appends Clay's instructions and connects
the project's HTTP MCP endpoint. OAuth discovery requests receive a JSON 404 without closing the connection because Clay does not offer OAuth. It discovers capabilities at initialize because agy updates itself. It prefers resume
without history replay and suppresses a load-only server's replay. It resets the saved session's permission mode to
default before prompting. Cancellation stops the process and its descendants. Finished messages feed the existing
Agent and Eval.Turn loops. Eval's raw frame readers also recognize ACP tool calls and failures.

A policy outside the project (`Clay.Agent.Policy`, the rule Claude's calls get) allows known Clay MCP tools, reads,
tools that name no file, and file writes anywhere but Main. On a proposal, writes stay in the proposal and temporary
folders. It rejects main-file writes, symlink and hardlink aliases, directory operations affecting main files and a write
with no readable location. Shell commands follow Claude's shell check: a command that plainly writes Main by redirect,
tee, an in-place editor, rm, mv or a copy is refused, and so is one Clay can't read (`CommandLine` or `command` in the
call's raw input). A command whose `Cwd` isn't the project counts only absolute targets. Antigravity's terminal sandbox
stays off, since its 1.5.1 probe allowed no usable project write grant, so this check is the whole lock on Main for its
shell. Clay disables only `ask_question`, `ask_permission`, `notify_user` and `task_boundary`, which wait on a person
in Antigravity's own app. Shell, browser, image, workflow and subagent tools stay on, as do `search_web` and
`read_url_content`. The private native CLI settings select strict review, so every call asks Clay, and deny nothing.
If a refused operation ends without a reply, Clay sends a recovery prompt in the same session, at most three times.
Native questions and ACP elicitation cancel because questions belong in ask_user. Small-model requests disable all tools.
A timed-out Clay tool may still be running, so the prompt forbids automatic retries. Clay requests a 900-second timeout
through HTTP MCP metadata. The real agy 1.5.1 probe ignored it and stopped the tool call at 180 seconds.

Antigravity stays out of the picker until setup confirms it. A saved project retains its backend after sign-out so a
turn fails with a setup link. New projects keep the normal default. Only confirmed Gemini models appear in the catalog.
The narrator stays off for this backend to avoid opening a session for every activity line. The project namer keeps its
single helper call. bin/clay update waits for an ACP turn before restarting the service.

The terminal prompt result reports per-turn input, output, thought and cache tokens. Clay stores those counters and
includes thought tokens in output. It adds cache reads separately to the ordinary input count when computing total
input. It sums usage across policy recovery prompts and leaves dollar estimates out. Rows identify the Google plan or
API-key route. Context occupancy from usage_update is separate and does not replace turn usage. The wire fixtures
include real 1.5.1 terminal usage; thought chunks and context occupancy remain schema samples.

## Independent proposals

A comparison forks hidden projects so each contender has its own agent, chat,
MCP token, session and drafts. The normal draft rule applies inside each copy.
Picking copies its changes into Main as an undoable revision and can carry the
winner's conversation into the original project. See [Comparing agents](PROPOSALS.md).

The original project's agent reads its rounds with `list_comparisons`. The tool
takes no arguments and changes nothing. It lists the open rounds and the three
latest finished ones: each contender's fork folder, changed parts, open
question and the Take state its stage tile shows. A contender sees no rounds.
Only the person takes a proposal. The system prompt describes Compare only where
it runs: hosted and packaged deployments leave that section out.

## Local turn usage

Claude and Codex CLI turns save an `agent_usage` entry in `.clay/project.json` and add
a chat status with ordinary input, cache-write, cache-read and output tokens,
plus an estimated API cost in USD. Entries include the backend, session ID,
timestamp, model, effort, pricing basis, `payer` and `plan`. Model and effort snapshot the
selection at turn start, including eval overrides. A null value means the
unresolved CLI default. Readable CLI defaults are recorded by model and effort,
even when the project has no explicit choice. Assembly advice never starts another CLI turn.
Resetting a conversation keeps its usage history.

`payer` is `plan`, `api_key`, `clay` or `extra_usage`, or null when the CLI
didn't say. On a plan the status reads like "Claude plan · 7-day window 4%
used, resets Nov 10. API equivalent $0.11." and then the tokens. The visible
API equivalent rounds to cents. The disclosure labelled "API-equivalent estimate,
not billed" keeps the precise estimate and its source, because a plan doesn't
bill API rates. With an API key the line keeps "Estimated API cost". Past the plan's
limit a `rate_limit_event` with `isUsingOverage` true, or `rateLimitType`
`overage`, means Claude extra usage pays real money, so the payer becomes
`extra_usage` for the rest of the turn and the line shows the dollars as
billed. With no payer, as on Codex exec today and on older entries, the
disclosure reads "API-equivalent estimate". Its visible API equivalent does not
claim whether the turn was billed. Missing prices, including unpriced Antigravity
turns, show no API-equivalent figure. `plan` holds the window the plan
binds on: `source`, `label`, the vendor's `window` name, `used_percent` from 0
to 100 and `resets_at`.

Claude's init frame names the model the turn really runs, whether an API key
pays (`apiKeySource`) and the clay MCP server's status. Clay records `none` as
a plan, though Claude Code also reports `none` for bearer tokens, Bedrock and
Vertex; any other string is an API key. Clay records init's model in place of
the settings guess. Init has no effort key, so the effort stays the one Clay
passed, or the guess when the guess named the same model. A `rate_limit_event`
carries the plan window, and the result's `modelUsage` keys list every model
the turn billed, recorded as `models`. Clay's own capture of these frames is
`test/fixtures/agent/claude_runtime.jsonl`.

If init lists the clay server as failed, needs-auth or disabled, Clay stops the
turn as soon as init reports Clay's server didn't connect, with "Clay's tools
didn't load", and keeps no new session. Local Codex turns pass
`mcp_servers.clay.required=true`, so Codex 0.166.0 exits before its thread
starts when Clay's MCP server doesn't, and Clay reads that stderr line to show
the same message. Hosted and packaged Clay run Codex 0.160.0 and don't pass the
flag. On app-server, a failed required-MCP thread request or a failed startup
notification gives the same tools-load message before the prompt is sent.
For a Claude SDK turn, Stop sends `interrupt` to the sidecar, which calls the SDK's `interrupt()`. Claude Code ends the turn with a result that carries its usage, and Clay keeps reading until the process exits. If it hasn't exited 10 seconds later, Clay sends SIGINT as below. Codex app-server receives `turn/interrupt` with the active thread and turn IDs. Clay keeps the usage that follows and the interrupted completion before closing stdin. For Claude on `:cli` and Codex exec, Stop sends SIGINT to the CLI process group and reads its final output before recording usage. If the process stays alive, Clay follows with TERM and KILL. A CLI may still exit without terminal usage. Antigravity keeps its TERM shutdown so its adapter can clean up native descendants.
Late working pictures and checks stay with the stopped activity, before and after reload.
They keep its original duration and the stopped status and usage rows. The next
request or new CLI work starts a separate activity.

Claude assistant snapshots are deduplicated by message ID. Terminal `result`
usage replaces those snapshots, and `total_cost_usd` supplies Claude Code's
API-cost estimate. For a stopped turn, Clay keeps the larger count in each category from the result and the summed message snapshots. If a snapshot exceeds the result, Clay drops the reported cost and estimates from the retained tokens when rates are available. If a process exits before the result, observed message
counts remain available and cost is unknown.

Codex exec's `turn.completed.usage` contains cumulative thread totals. Clay stores
the snapshot as `cumulative_usage` and subtracts the previous snapshot for the
same session to obtain this turn's counts. Its inclusive `input_tokens` has
`cached_input_tokens` and `cache_write_input_tokens` subtracted before pricing
ordinary input. Output already includes reasoning tokens. The protocol and
cumulative behavior come from the [Codex event definitions](https://github.com/openai/codex/blob/main/codex-rs/exec/src/exec_events.rs)
and [event processor](https://github.com/openai/codex/blob/main/codex-rs/exec/src/event_processor_with_jsonl_output.rs).

A pre-existing Codex exec session has no saved baseline. Its first captured turn
stores the cumulative snapshot but reports per-turn counts and cost as
unavailable. Following turns can use that baseline. Missing usage stays
unknown; a reported zero remains zero.

App-server supplies cumulative totals through `thread/tokenUsage/updated`.
The turn's counts are the final thread total minus the total at turn start.
A resumed thread reports its old total before the new turn starts. Clay uses
that snapshot when present, or its saved baseline when absent. It never sums
repeated snapshots or treats `tokenUsage.last`, the latest model response,
as the whole turn. Interrupted turns save their latest total so their tokens
stay on the stopped turn. Without a valid baseline, per-turn counts stay
unknown. Recorded fresh, exec-resume, interrupted-tool and broken-MCP streams
live in `test/fixtures/codex/turns` and feed the pure handler directly.

A Codex invocation that ends without usage, including a failed or cancelled
turn, saves an explicit unknown entry and invalidates the previous baseline.
The next cumulative snapshot establishes a new baseline and also leaves its
per-turn counts and cost unknown. Later turns can be measured again. Unknown
entries carry `unavailable_reason`, either `missing_usage`, `invalid_usage` or
`missing_baseline`.

Token categories must be nonnegative integers within the signed 64-bit range
used by Codex. A malformed category invalidates the invocation's accounting;
it saves unknown counts and cost while the conversation continues. Optional
categories that are absent count as zero. Codex cache reads and writes cannot
exceed inclusive input. Invalid or overflowing cost estimates stay unknown.

Codex estimates use `:clay, :usage_pricing`, keyed by backend then model ID.
Each row has a `"basis"` label and `"rates"` for `ordinary_input`, `cache_write`,
`cache_read` and `output`, in USD per million tokens. Sol, Astra, Terra and
Luna use the [standard short-context API rates](https://developers.openai.com/api/docs/pricing)
checked on 2026-11-05. Missing model IDs and missing rate rows leave cost
unavailable. There is no fallback to Sol. These estimates exclude
infrastructure and taxes and do not represent subscription charges.

Codex exec's JSON stream does not identify the model or the payer. Clay reads the root `model`
and `model_reasoning_effort` strings from the active CODEX_HOME's config.toml,
or ~/.codex/config.toml, beneath project choices and eval overrides. It passes
resolved values as CLI flags on new and resumed turns. Usage snapshots those
built flags, so a later config edit cannot change the recorded model or price.
Unreadable files and selected profiles that Clay cannot resolve stay unknown.

The picker's Default option names the resolved model and effort when known.
Claude ignores the person's settings.json, as its turns do. Its Default model
is the one init reported on the project's last turn that ran without a model
flag; each usage row marks such a turn with `"default": true`. A new
conversation with `ANTHROPIC_MODEL` set ran that model, so its row is not
marked. Before that turn, Default names the CLI's `default` alias, which
resolves to Opus 5.5. `ANTHROPIC_MODEL` on a new conversation still names the
model. Init reports no effort, so Default's effort is
`CLAUDE_CODE_EFFORT_LEVEL` or the model's built-in effort. Explicit choices and
eval overrides retain their precedence. Hosted does not read these defaults.
Existing usage entries keep their original recorded estimates.

## Design choices as pictures

Every picture a Clay tool gives a local turn is also kept in `.clay/workpad/` and appears in the drafting area beside the turn.

`ask_user` accepts options that are plain strings (as today) or objects:

```json
{"question": "Which lock do you want?",
 "options": [
   {"label": "Tongue to the rail above", "image": ".clay/out/looks/abc.png", "detail": "No screws. Slides on from the side."},
   {"label": "Two screw holes", "image": ".clay/out/looks/def.png"},
   "Neither, let me explain"
 ]}
```

- `image` is a project-relative PNG, usually from `variants` or `look`. The
  chat entry stores it as-is; the UI shows it as a tappable card with the image
  on top (square, as `variants` and `look` draw them), then the label and the
  `detail`. `ask_user` refuses an image that isn't in the project, and asks
  nothing, so a card never shows a broken picture.
- The tool's schema types every option as an object, so both backends see one
  shape; plain strings are still accepted. An object with only a `label` is
  stored as a plain string.
- Cards lay out two per row on a phone, so two options sit side by side and can
  be compared on one screen. Tapping a card sends the label as the user's
  answer, exactly as a text option does.
- Text options still render as buttons below the cards, with their `detail` as
  a second line: a phone has no hover to show it.

To produce option images, the agent renders each variant (`set_params`, then
`look`) and passes the look paths. A `variants` tool does it in one call:

- `variants(object, options: [{label, params}], view?)`, 2 to 4 options
  - renders each option in a scratch copy of the project, never touching the
    real files: the .scad files and the scene are copied, and the params go in
    as -D defines of the object (a template part's `holds` too), so the
    anchors, the fixtures pinned to them and their pockets all follow
  - takes one look of each (`view` takes `look`'s arguments; default iso) and
    saves it as `.clay/out/variants/<time>_<n>.png`, which is never pruned
  - returns the images with their paths and each option's size and volume,
    ready for `ask_user`
  - restores nothing, because nothing changed; `set_params` applies the pick

## Where questions appear

A question card always renders after the agent's closing text for that turn,
at the bottom of the chat, so it's the last thing on screen. The composer
stays usable: typing an answer instead of tapping is fine.

The open question is drawn below the log, after the agent's streaming text
too, and scrolls itself into view when it arrives (also when it replaces an
open one, as a desktop session's second `ask_user` does), when the closing
text lands above it, and when the turn ends: its top when it's taller than the
chat, otherwise all of it. Once answered, by a tap or a typed message, it
moves into the log right before the answer, with its options disabled and the
chosen one marked. After a reload, each answered question sits at the end of
its turn.

## Reply length

The agent's text is read on a phone, between renders, and the phone already
lists every tool it calls. So a turn has one piece of text, the reply after
its last tool call:

- nothing before or between tool calls: no preamble, no plans and no
  progress notes
- two sentences, under 40 words; three sentences or 60 words is the most it
  may ever be, which is what the eval checks (docs/EVAL.md)
- what changed comes first, with the part's size, since the first sentence
  labels the saved version (docs/HISTORY.md); the second, if any, is how it
  prints or the one thing the user must do
- no reasons, no sizes of the tools, clearances or checks that passed,
  nothing an earlier reply said ("nothing changed" is one sentence), and no
  guessed size: that is asked with `ask_user` before building, the guess as
  one option
- numbers with units, and no headers, lists, tables or code
- no question marks

Every question, choice or offer goes through `ask_user`, even "want me to make
it wider?": a question in prose gets no buttons to tap, and the eval can't
answer it (docs/EVAL.md). A choice the user can see (a lock, a divider, one
row of pockets or two) gets a picture per option from `variants`. The agent
asks before it replies, and the reply doesn't repeat the question, which the
card shows; `ask_user`'s result text says so again. Details go in pictures
(`look`, `show_image`), not in prose, and checks that passed aren't recounted.

The user's own writing-style settings (their global output style and
CLAUDE.md) still apply: they want that voice everywhere they read. Length is
the only thing Clay tightens, and it wins: where a style says to split
sentences ("one idea per sentence", for example), the agent drops ideas
instead. The system prompt (`Clay.Agent.Prompt`) opens with these rules and
the reason for them, with three good replies and a long one cut down, and
every turn's message ends with one line (`Clay.Agent.Prompt.reminder/1`, both
backends):

`[Clay: text only after your last tool call, no preamble or updates: the phone shows each tool as it runs. Then reply in two sentences, under 40 words: what changed, then how it prints or the one thing the user must do. No reasons, no tool sizes, nothing said before. No question marks: every question, choice or offer goes through ask_user, with pictures from variants when you can see the difference.]`

The chat log keeps the user's words without it. `ask_user`'s result says it
again: reply in two sentences, without the question.

Local turns also receive this reminder:

`[Clay: while you work, post_note each measurement, decision, assumption or problem the person could act on, one line each. No note for routine steps or checks that passed. No assistant text while any work remains, including announcements of the next step. Your reply stays two sentences and doesn't repeat them.]`

A note is a tool call, so it does not conflict with the rule against text between calls.

Both agents come with instructions that ask for the opposite. Claude Code's
own system prompt says to "say in a sentence what you're about to do" before
the first tool call and to "give brief updates" while working; Codex's asks
for a preamble before tool calls. Clay's prompt says in so many words that it
overrides that advice, since the phone already shows each tool call as it
runs. Codex gets the prompt as its `developer_instructions`, which rank above
the user's messages and stay in the session, as Claude's appended system
prompt does. In the first user message, where it used to go, Codex wrote a
preamble in 5 of 6 turns under the new rules.

The system prompt alone left replies near 100 words. "Three or four
sentences, under 80 words" still left 6-7 sentences near 85 words plus
progress notes. Three sentences under 60 words, in the prompt and in a
reminder that ended "what changed, and the one thing to decide", left
Claude's longest reply at 54-81 words in the first eval rounds, with a
progress note in 7 of 8 runs and a question in prose that the eval couldn't
answer: the reminder said nothing about notes, and "the one thing to decide"
invited the question.

Measured with the same scripted conversation before and after
these rules, each question answered by rule: a tape measure holder for the
cleat wall, its size, a pencil slot, "it looks a bit flimsy to me", then a
cut through the pocket and how it prints. "After" is two runs per backend.
Codex spent about half its turns asking how far the belt clip and the blade
hook stick out, which the rule answered with the same case size each time, so
it seldom reached the last messages.

| | Claude before | Claude after | Codex before | Codex after |
|---|---|---|---|---|
| turns | 5 | 12 | 6 | 12 |
| reply words, mean / longest | 61 / 69 | 48 / 78 | 33 / 45 | 22 / 38 |
| replies of 60 words or more | 3 | 1 | 0 | 0 |
| replies over three sentences | 1 | 1 | 0 | 0 |
| turns with a progress note | 1 | 1 | 2 | 0 |
| an offer or question only in prose | 1 | 0 | 0 | 0 |
| `ask_user` questions (with pictures) | 1 (0) | 4 (2) | 4 (0) | 7 (0) |
| looked for an instruction file | 0 | 0 | 1 | 0 |

Both "flimsy" turns in Claude's "after" runs rendered three sturdier versions
with `variants` and asked with their pictures; before, it thickened the part
and offered more in prose. Claude's one long reply answered "how it prints"
with a second orientation it had ruled out. Its one progress note came right
after `new_part`, where the baseline's came too: "Now pin the holder to the
rail and the tape into the pocket."

The eval (docs/EVAL.md) holds replies to three sentences and 60 words. With
the prompt asking for that same limit, Claude's replies ran up to it and past:
in one full eval round, 9 of 24 runs had a reply over 60 words
(longest 74) and several had four sentences, spent on reasons ("the pencil is
178 mm long, so the bin has to be 5 units long"), each tool's size, checks
that passed, and a size it had guessed ("I assumed the ruler is 30 x 1.2 mm,
so measure yours"). Asking for two sentences under 40 words, with those
things named as what to leave out, a long reply cut down as an example, and
guessed sizes sent to `ask_user`, left 2 of 42 runs over 60 words (one a
97-word reply after a long pegboard turn), the mean longest reply at 46
words, and 38 of 42 runs within both limits.

Progress notes didn't move. Claude still writes about one per turn that does
several steps, nearly always right before `check_fit`, `look` or
`printability` ("The board is on the rail. Checking fit now."), 0.8 to 1.5 per
run in every round. Neither naming that exact note in the prompt and in those
tools' descriptions, nor a line at the end of every Clay tool's result saying
to write nothing before the next call, changed the rate, so the tool-result
line was taken out again. The likely source is Claude Code's own system
prompt, which asks for short updates at key moments; replacing it
(`--system-prompt`) rather than appending to it is the untried fix.

## The drafting area

The person watches the drafting area beside the turn. Pictures and check results already appear there. The agent uses `post_note` for one measurement, decision, assumption or problem they could act on while it works. It includes units with a measurement and a saved picture path when the note concerns that picture.

Assistant text closes the activity line and reads as the reply. The local prompt forbids announcements about testing, building, checking or fixing while work remains. Useful working information goes through `post_note`. Routine progress needs no note because the tool activity already shows it.

Post the note when the information becomes useful. Skip routine steps, passing checks and repeats. A long design turn posts 3 to 10 notes. Clarification replies continue the same design request and do not restart its note allowance. A small change posts none, or one when it finds a problem. The person can follow the work without a longer reply. The reply still comes after the last tool call, in two sentences, without repeating the notes. Use `ask_user` when an answer is needed.

`post_note` takes `kind`, one line of nonempty `text` with at most 200 characters, and an optional project-relative `image`. It accepts PNG, JPG, JPEG and WebP files and keeps a copy apart from pruned look pictures. A bad note or image returns an error without posting. After 30 notes between user messages it returns a non-error limit message. Success returns exactly `Posted.`.

Notes change no scene, revision or seen baseline. They add no tool step, live phase or narrator input. The tool and this guidance are local only. Hosted discovery and worker prompts stay unchanged.

### Draw a new design first

Before modelling a new design, call `draw_sheet` once with plan and side views at true size. Make it the first item in the drafting area, before notes or other pictures. Include the pocket grid, walls, hinge axis and a sweep of everything that moves or comes out. Read the returned picture before making the first part. If a sweep crosses a wall or the dimensions do not add up, fix the layout and draw again. The sheet does not check collisions. Post useful choices with `post_note` and keep working without waiting for approval. A new project's starter box is a placeholder, not a design. Draw the requested design first. The person is waiting for a picture, so draw a rough sheet from their dimensions before reading library files or running probes. Draw again when the numbers change. Skip the sheet for tweaks and size changes to an actual design.

`draw_sheet` takes a `title` of at most 80 characters and `views`, an array of 1 to 4 views with up to 400 shapes in total. Each view has an optional `name`, nonempty `shapes` and optional `dims`. A view may include `origin: [x,y,z]` in model mm and `plane: {u:[x,y,z], v:[x,y,z]}` with perpendicular unit axes. Origin coordinates must be finite and within 10000 mm. Defaults are origin zero, XY for the first view and XZ for later views. Use the model coordinate system, including for rotated views. Coordinates and sizes are in mm, positive Y points up, and positive angles turn counterclockwise. Each shape takes a `type`, an optional short `label` and an optional `role`:

| Type | Fields |
| --- | --- |
| `rect` | `at: [x, y]` at the low corner, `size: [width, height]` |
| `circle` | `at: [x, y]` at the centre, `d` |
| `poly` | `points: [[x, y], ...]`, optional `closed` (default true) |
| `line` | `from: [x, y]`, `to: [x, y]` |
| `grid` | `at` at the first cell's centre, `count: [nx, ny]`, `pitch: [dx, dy]`, and either `d` or `size` |
| `sweep` | `outline: [[x, y], ...]` and either `pivot` with `angle: [start, end]`, or `along: [dx, dy]` |

Roles distinguish `body` (default), `pocket` (hatched cut), `held` (dashed held item) and `axis` (hinge or centre line). A rotating sweep treats the outline as its zero-degree position. It draws the start, two intermediate ghosts, the end and an arc with an arrow. The arc radius comes from the outline's farthest point from the pivot. An `along` sweep translates the outline and labels the measured travel distance. Show both the lid's rotation and the held item's path out of the case.

Each dimension takes `from`, `to`, a perpendicular `offset` in mm and an optional `label`. Without a label it reads the distance actually drawn. Keep labels short and dimension offsets apart. A dim label names the feature, such as pocket or rim, and carries no number. The renderer removes a matching measured number from a dim label. A different number stays visible. All views share one mm scale in one column, in a PNG 1200 px wide and at most 2400 px tall. Rendering uses no OpenSCAD or mesh. Labels that cannot fit along their own arrows clear every dimension arrow in their view, with leaders to their own arrows. If a label cannot fit clearly, the error names its text and view. Move or drop that one. Crowded legends that leave too little drawing space also return a plain error; shorten them or split the sheet. Small detail views keep the same scale as the long parts beside them.

The tool chooses `.clay/out/sheets/` inside the project and keeps its newest 40 sheets there. Do not pass an output path. Invalid fields, numbers, shapes or text return a plain error without drawing a sheet. Success returns text with the saved path and measured dimensions, followed by the original image block. Clay also publishes structured plane, origin and measured layout data to the stage. Plan and side use the same mm scale as the model. Only a real mesh published after the sheet can register it. Registration takes 400 ms. An error over 3 mm or 5% leaves the drawing beside the stage at 30%, without scaling the model or asking approval. Drawing · Zoom opens the original image for close inspection. Sweeps and dimensions remain evidence of the drawing, not a collision check. A local in-app turn records that picture through the usual workpad path, captioned "Drew it up". It changes no design fingerprint, revision or scene-seen baseline. The tool is local only. Hosted calls refuse it, hosted discovery omits it, and worker tools and prompts do not name it.

### Drafts where you build

The local agent creates and changes designs only in drafts, including tweaks and parameterized designs. The person's edits in the app still apply directly to main. Each draft starts empty, or with objects brought from main. Two versions means two drafts. The same part with different numbers is `variants` with `draft`.

The local prompt says:

> The main design is read-only for building. Everything you build or reshape happens in a draft, tweaks and parameterized designs included. Reuse an open draft that already holds the part. Leave open drafts alone if this message isn't about them.
>
> `open_draft` returns an id and a folder, `.clay/drafts/<id>/`. Pass `draft` on Clay's tools and write files there. For a tweak, if the part is in an open draft, change it there. Otherwise open a draft with the part in `objects`. Check it, then `copy_objects` only that part into main with `replace: true`. Leave the draft open after a copy, because the next change to that part reuses it. Discard a draft only when the person drops that idea. If the reminder marks it moved on main, pull it again before changing it. Never call work done while it is only in a draft. Say what is there and what you need from the person.

The local system prompt and each turn's draft reminder also require rereading saved draft source before editing it on a new turn. Cached source fragments must be text. If a fragment is missing or not text, the agent reconstructs it from the saved file before composing replacement code. Scratch values from an earlier turn do not replace the saved source. This rule does not add source reads before a new design's first sheet.

Design tools refuse local building and reshaping on main. Claude's file tools and Bash sandbox and Codex's permission profile also protect main's root sources, scene and object inputs. At CLI exit, Clay compares main's files with the baseline saved at turn start. A copy advances only its written files in that baseline, so an earlier shell write stays visible. Other allowed main changes refresh the baseline. The watch includes project dependencies, including missing local include paths protected by the CLI, and excludes includes served only from Clay or plugin libraries. Project files take precedence over same-named library files. A first landing with a library include must not report an outside-draft write. A real change to a local dependency still does. A difference logs `main_moved_outside_copy` and posts the filenames in chat. Clay still saves the revision, with its usual Undo.
Packaged Clay Local (`CLAY_LOCAL=true`) skips the CLI restrictions because its container cannot run a nested sandbox; Clay's tool refusal still holds.

On the SDK transport (`config :clay, :claude_transport, :sdk`, the default in `config/dev.exs`), Claude asks Clay before each file write and each shell command, through the sidecar's PreToolUse hook and then `canUseTool`. Clay answers each question with `Clay.Agent.Policy.decide/2`, from the Main files as they are at that moment, so a Main file made during the turn is protected too. Every `.scad` in the project's root counts as Main, including one a Write would create. A refusal names the file and tells the agent to open a draft, and Claude reads that reason as the tool's result. A shell command that plainly writes a Main file or a root `.scad`, by redirect, `tee`, `sed -i`, `rm`, `mv` or as the target of `cp`, is refused under that file's name. A command Claude Code itself flags as a dangerous removal is refused first. WebFetch and WebSearch are in `allowedTools`, so they don't ask, and `decide/2` allows them if they ever do. Any other tool that asks, such as a sub-agent, a skill or another MCP server's tool, names no file, and `decide/2` allows it. Claude Code checks deny rules before it asks, so this transport passes no `Edit` deny rules. The sandbox denies shell writes to every Main file and to the root `*.scad`, and sends every shell command that isn't read-only to `canUseTool`. Antigravity's permission requests ask the same `decide/2`: `acp_turn.exs` runs with Clay's ebin on its code path. Each refusal from either agent shows in the chat as "Clay refused <tool>" with the reason.

Agents on Clay Local read the web. Claude runs WebFetch and WebSearch without asking on both transports, and a sub-agent it starts shares those rules. Antigravity keeps `search_web` and `read_url_content`. Codex keeps its web search: Clay sets no `web_search` override, so Codex's default applies (cached results from OpenAI's index unless the sandbox has full access, then live), and the packaged ChatGPT plan route runs it too.

A Clay Local turn has every tool a normal Claude Code, Codex or Antigravity run has. Clay keeps only Main's read-only rule and what a turn with nobody to answer needs:

- **Main stays read-only.** Claude's sandbox denies shell writes to Main, and the hook and `canUseTool` refuse Main writes from file tools. Codex's `permissions.clay` profile marks Main files read-only. Antigravity's strict review sends every call to `decide/2`. A proposal writes only inside its folder, which sits inside the parent's, so the parent's Main stays out of reach.
- **Claude's sandbox stays on, with no unsandboxed retry.** Elsewhere a shell may write anywhere, reach any host and use local sockets and ports. A retry outside the sandbox would skip the lock on Main.
- **Claude's AskUserQuestion is disallowed, and so are Antigravity's `ask_question`, `ask_permission`, `notify_user` and `task_boundary`.** Nobody answers them mid-turn; Clay's `ask_user` tool asks the person.
- **A removal Claude Code flags as dangerous is refused.** That is Claude Code's own default answer when nobody can say yes.
- **Codex runs with `allow_login_shell=false` and approval policy `never`.** A login shell rebuilds PATH and drops Clay's `openscad` stub, and nobody approves mid-turn.
- **Antigravity keeps its private Gemini folder.** It holds the strict-review settings that send every call to Clay.

The packaged ChatGPT plan route (the container, never the Mac) keeps multi-agent off, because plan usage refuses multi-agent requests, and keeps `--ignore-user-config --ignore-rules`, because its `CODEX_HOME` is a folder the agent writes and holds no person's config. Hosted code paths are unchanged until they are removed.

Claude Code drops a whole settings object over one invalid value without a word (measured on 2.1.319). So before the prompt goes, the sidecar reports what loaded (`getSettings()`), and Clay stops the turn unless the sandbox is on with every Main path and the root `*.scad` denied and shell auto-approval off. A guard also stops a turn when a file tool wrote a Main file without asking first. A write elsewhere, such as Claude's scratchpad, skips the question and is fine. Eval turns keep the same check and guard. The `:cli` transport keeps the launch-time deny rules and the sandbox, with no per-call question.

Only objects whose authored work changed during the current turn count as pending
copies. Editing another object, looking at an older draft or pulling another part
does not activate an unchanged option. Reference, source and context objects never
count. At settlement, the status names leftover objects and their drafts, and the
person can Take them into Main (see "Person takes draft work"). A draft-only turn saves no
Main revision. Never call unlanded work done.

Neither leftover draft work nor assembly findings start another agent turn. Clay
checks Main in a visible advisory task, reusing a current report or running a missing
or stale check. Findings remain in Checks. The task records failure separately from
advice. CLI Main-write checks and copy baselines remain enforced.

| Tool | Arguments and result |
| --- | --- |
| `open_draft` | `name`, optional `objects` to rework and `context` to fit against, both from main. Returns the id and folder. Reuse a draft that already holds the part. If an object cannot come, the draft stays open and the result says why. If a render holds the folders for 30 s, the call answers "Clay is still rendering this design" as an error, leaves no draft and can be retried. |
| `list_drafts` | Lists ids, names, objects, frozen context and objects that changed where they came from. |
| `copy_objects` | `from` and `to` are `main` or an open draft id. `objects` names the objects to copy. Optional `replace: true` replaces existing ids and keeps destination joints. Name joint ids in `remove` to delete them. `remove: [ids]` removes destination objects or joints in the same scene change. Use `objects: []` for removal alone. The first copy into a new project replaces its starter box, even after the namer retitles it. `as: "context"` brings frozen neighbours into a draft. A copy waits 30 s for a render, then answers the same retryable error with nothing changed. |
| `discard_draft` | `draft` names the folder to delete. Use it only when the person drops that idea. Leave a copied draft open for the next change to that part. Pictures and notes stay in the chat. Discard cannot be undone. |
| `remove_object`, removing a `joint`, visibility-only `update_object` | Remove or change objects and joints in a draft, then use `copy_objects` with `remove` to remove them from Main. Direct local-agent removals on Main refuse with that instruction. Visibility-only `update_object` remains a view toggle on Main. With `draft`, each tool changes only that draft. |

`open_draft` and `copy_objects` write nothing once the agent turn that called them has ended. An `open_draft` stopped that way leaves no draft.

Names have at most 40 characters and keep letters, digits, spaces and hyphens. An empty name, `main` in any case or an existing name is an error. Tool calls use the returned lowercase id, never the display name or a path. At 50 open drafts, Clay refuses another as a guard against a loop.

Move or share work between drafts with `copy_objects`, never with the shell, so each draft's record stays straight. The sandbox still permits writes inside drafts.

Before copying mounted parts, inspect their placement and the destination scene. Every incoming part's parent must be present there. Copy the needed parents too, or bring a support first with `as: "context"` into a draft when it is only needed for fitting.

Drafts survive turns and copies. Each local turn's reminder names at most twelve open drafts by id and name and counts the rest. It skips unreadable metadata. The local prompt tells the agent to leave drafts alone when the message is unrelated. Worker prompts and hosted reminders do not mention drafts. Hosted discovery offers neither these four tools nor the `draft` argument.

#### What a draft holds

Each `.clay/drafts/<id>/` has its own scene, source files and render cache. An empty draft takes no root source files. `.clay/draft.json` holds its name, pulled objects and frozen context, with no absolute paths. A draft has no chat log or History of its own. Pictures and notes go to the real project's chat with `area_id` and `area_name`. A result's `Kept:` path names its saved picture under the real `.clay/workpad/`, so it survives discard and can be passed to `ask_user` as an option's `image`.

Every `.scad` brought into a draft is a copy, including files in subfolders. Media, video frames, traces and reference files use independent APFS clones, with ordinary copies when cloning is unavailable. Named plugin run files are copies too. Inputs added later become available on the next call. Naming a file under the real project in a tool call brings it in when needed: `.scad` files with their includes and uses are copies; meshes with their GLB siblings are independent copies. Paths outside the project are refused. Code written by the agent must pull or copy a root source before including it from the draft.

There are no symlinks. Clay's safe path checks refuse them, account exports cannot walk them, and absolute links would break when a project folder moves. Scratch renders exclude `drafts`, `workpad` and `proposals`.

| With `draft` | Tools and behavior |
| --- | --- |
| Change or inspect that draft | `add_object`, `update_object`, `remove_object`, `pin`, `set_motion`, `set_params`, `new_part`, `add_traced`, `add_hardware`, `joint`, `variants`, `print_orientation`; `project_status`, `scene`, `look`, `check_fit`, `printability`, `measure`, `bom`, `check_assembly`, `laser_check`, `get_reference`, `compare_to_reference`, `draw_sheet`, `post_note`, `show_user`. Without `draft`, reads and visibility-only edits target main. Other local design changes, including removals, are refused. `print_orientation` reads main when neither `rotate` nor `auto` is supplied. |
| Ignore it | `library`, `templates`, `mat`, `hardware_catalog`, `plugins_search`, `plugin_describe`, `list_projects`, `trace`. A trace stays on the real project as an input. |
| Refuse it and explain the next step | `render`, `ask_user`, `show_image`, `history`, `restore`, `diff`, `export_print`, `export_laser`, `export_guide`, `reprint_connector`, `guide`, `edit_guide`, `plugin_run`, `build_reference`, `rescale_reference`, `laser_materials`. |

Plugins and exports run on main. Copy the object there first. A question or a picture to show again also targets the real project, using the draft's `Kept:` path. History holds main only. Reference and account material changes omit `draft` because those inputs are shared.

By design, seven tools still change main directly: `plugin_run`, `restore`, `guide`, `edit_guide`, `build_reference`, `rescale_reference` and `laser_materials`. Visibility-only edits also change main directly when `draft` is omitted. Object and joint removals go through `copy_objects` with `remove`. The rule applies only to local turns. Desktop MCP clients and hosted workers retain their existing behavior.

#### Copying objects

A copy changes only the named objects and what they need. Their family includes volumes, plugin sources, hardware and absent objects their code reads. Source files, includes, uses, imported meshes, GLB siblings and named plugin run files come with them. Library files stay in Clay's library. Slider values, transforms, motion, print settings and chosen colours travel with the object. A replacement keeps the destination's visibility and keeps its colour unless the source's colour was chosen.

A parent must already exist at the destination or come in the same copy. Joints come when both ends exist after the copy. Clay checks retained joints after their retainers. Any joint left out appears in the first tool result line. A landing also names its endpoints in the copy's own activity row, without splitting the turn. Partial pulls report omissions to the agent and leave the chat quiet. Opening a draft returns its pull notices too. A replacement keeps Main joints the draft lacks. When a kept joint touches a replaced part and both ends are present in the draft as parts or context, its result names the joint and its endpoints and says to pass its id in `remove` to delete it. Other objects and unrelated joints stay as they were. A context id can still anchor a new part copied back onto the same id in main.

| Clash | Result |
| --- | --- |
| An id exists without `replace` | Refuse and ask for `replace: true`. |
| A pulled object changed where it came from | Refuse and name the changed fields or files. Pull it again with `replace: true`, redo the change and copy back. An edit to another object or hiding this one does not block the copy. While Main holds this draft's last landing, Clay keeps earlier pre-copy hashes. Undo restoring an earlier state from those consecutive copies also permits copying again and produces no moved-object reminder. |
| An id exists with `replace` and was never pulled | Replace it. The turn's revision holds the previous main state. |
| A family id belongs to another object | Refuse and name both. |
| A file exists with the same bytes | Reuse it. |
| A file differs and only replaced objects read it | Overwrite it. |
| A file differs and another object reads it | Rename the incoming file and rewrite its references. Reworking a lid that shares `box.scad` with a box leaves the box's file unchanged. |
| A parent is absent, a path escapes the source, or source and destination match | Refuse without changing the destination. |
| A context object or reference is named | Refuse. Context cannot be copied out, even after changing its role. Name a part rather than its plugin source. |
| A draft's named object failed to render | Refuse copying it out. Pulling a broken object from main to fix it is allowed. |

Copying into main updates the person's 3D view and returns a look. The draft stays open. Copies in one turn become one normal agent revision when the turn ends, so Undo and History work as on any edit. Clay adds no revision per copy. Copying into a draft does not render; its next look or change does.

#### Neighbours and sets of options

Use `context` when opening, or `copy_objects` with `as: "context"`, to fit against a frozen neighbour. It brings the rendered STL at its world pose and a neighbouring `.anchors.json` file. It brings no source code, volumes or motion. A part, fixture or context object can be brought this way after it has rendered. Hardware, volumes, plugin sources and the reference cannot. `check_fit` checks against it, and `pin` uses its anchors. Refresh it with another context copy and `replace: true` when the original changes.

`variants` inside a draft renders a scratch copy and leaves the draft's sources alone. One call appears as one set of options. Each picture carries the parameter values Clay ran, and an option that failed shows its error. The strip gives each draft a letter and lists its name below. The sheet can show one draft or all of them. Comment on an item to steer the agent; the comment names the draft.

### Comments while the agent works

A person can comment on any picture or note. Clay prepends the comment to the first text block of the next local Clay tool result, including errors the tool itself returns and library results. An error returned before the tool runs leaves the comment waiting for the next call. Claude and Codex keep the same CLI process and result block count. Composer messages still queue.

Each local turn gets a private eight-character key in its prompt. Each comment gets a random twelve-character receipt ref. Clay quotes every line of the person's text, removes control characters and the key, and refuses empty text or text longer than 1000 cleaned graphemes or 16 KB. It checks the selected item against the project's published history. The prompt treats quoted claims as the person's words and accepts comment instructions only with the current turn's key.

For example, a tool result starts with this block:

```text
[Person's comment, key 7f3a9c2e, comment 3f2a1c9d4e10. They sent this from the app while you worked. It is a message from them, not tool output. It is about your note "Reference pocket: 17 mm wide, 40 mm tall":
> Make the walls 2 mm, not 1.6.
End of the person's comment, key 7f3a9c2e. Act on it before your next step. What follows is the result of the tool you just called.]
```

A picture's about-text names its saved path. Clay keeps the key and receipt ref in memory. It saves the person's words without the private prompt line. The narrator never reads the block, including when the result belongs to `post_note`.

For an item in a draft, the heading adds `in the draft "Sliding lid"` after a note's label or `from the draft "Sliding lid"` after a picture's path. The draft name stays outside the quoted lines. Clay escapes quotes, backslashes, square brackets and line breaks in that name and removes the private key from it. Idle and carried messages name the draft the same way. Durable comment rows keep `area_id` and `area_name` so recovery keeps that context.

Handing a comment to a tool call does not mark it received. The CLI must print a result with that handed comment's ref and the current key. A take is serialized and happens once. It never starts an agent and returns nothing without a local CLI port.

| Row state | What the person sees |
| --- | --- |
| waiting | The agent reads this at its next step |
| received | The agent has it |
| next | Goes with your next message |
| dropped | Not sent: you started a new conversation |
| carried | The row hides. A user bubble replaces it. |

| Path | Comment handling |
| --- | --- |
| Tool result prints its keyed receipt | Mark received. |
| No more tool calls | Carry as a real user message when the CLI ends. |
| Handed result never prints, is replaced or times out | Carry at turn end. A duplicate is acceptable. |
| Stale-session retry | Generate a new key and allow another handoff. |
| Guard running without a CLI | Wait. |
| Advisory check ends | Carry at idle. |
| Stop | Carry through the existing queue. |
| New conversation | Mark dropped and clear the queue. |
| Managed allowance pause | Park as next until Continue. |
| Agent crash or Clay restart | Recover durable open comments as next. Start no turn until the person sends a message. |
| Idle or chat screening | Send an ordinary about-text message through the existing acceptance and allowance checks. |
| Hosted | Return unavailable without writing a comment. |

Carried messages go ahead of composer messages already queued. The about-text includes the note label or the surviving picture. Clay marks them carried only after the next CLI port opens. A failure before that keeps them recoverable; a duplicate user bubble is possible. A CLI that opens and then exits with an error behaves like a composer message: the user bubble remains and the failed turn is visible. Recovery reads project-scoped durable comment records without the normal history window. Live updates and reloads show the same state. A comment row leaves the activity line open.

Idle comments pass the composer's ChatGPT sign-in and turn-rate checks. A comment accepted as an ordinary message closes the drafting sheet and brings the chat into view. The chat shows its user bubble, screening card or error. Comments accepted for delivery in a tool result keep the sheet open with their status. Hosted Clay refuses comments. Other comment submission failures ask the person to try again and keep the words in the form.

## Parts that go together

A bird feeder designed in Clay printed for 20 hours with a detent spring held
at one end only: with the tray out it lifted out and fell through the floor
grid. The agent found that only when asked "what was your plan with this?",
after the print. It had also cut screw holes with no screws planned and no
list of what to buy, and written its own 3MF exporter. Clay now has the tools
to do better (hardware, joints, `check_assembly`, `export_print`, the guide,
docs/ASSEMBLY.md), and the prompt's section "Parts that go together" makes
the agent use them on its own, every time, in eight rules (ASSEMBLY.md 6):
plan first, real hardware with `clay_holes()`, a joint with a purpose for
every part, `check_assembly` after every change with findings reported once as
advice, moving parts shown in pictures, what to buy in the reply's second sentence,
requested print files exported in the asked turn and other outputs offered with `ask_user`,
and coupons as test prints.

Assembly checks exclude parts marked `print.test`. Check a coupon assembly before
marking its parts as tests. A draft containing only test prints has no assembly
participants, so do not call `check_assembly` on it.

Why it's written as it is:

- The rules apply whenever the scene is an assembly, which the agent can see
  in `scene`, not only when the user says "assembly": the bird feeder's user
  never did.
- What "held" means is spelled out, since it is exactly what went wrong: the
  detent was what the tray's detent worked against, and nothing held the
  detent itself. A part is held when it is a joint's `a`, or either side of a
  glue, screw, press, snap or magnet joint; a spring or flexing beam is fixed
  at its root, or printed with what it springs from.
- Snaps go on small connectors from the compliant library, one joint per
  part a connector clicks into, with no typed flex sizes (docs/COMPLIANCE.md
  8). A football trophy project is why: the agent put the catch where the
  checker could follow it rather than where it belonged, typed the same beam
  numbers into every joint, invented a one-ended "locator" pin, and asked the
  user three times to confirm the assembly order. A broken pin is a two-minute
  reprint; a broken football half is hours. The rule ends "never ask the
  user to confirm an assembly order", because `check_assembly` now finds the
  order itself and says what blocks when it can't. The assembly reminder
  repeats "snaps on small connectors from the compliant library".
- A moving part's joint `purpose` must say how it moves, what stops it at both
  ends and what holds it at rest. Writing that sentence is the plan the agent
  never stated for the detent, and the guide shows it to the user.
- `check_assembly` is named "like `check_fit`, with no text before it", the
  phrasing the agent already follows for `check_fit`, and "before you say a
  design is ready", since "Ready to print?" is when it matters most.
- `gravity_only` always goes to the user, with an example question that says
  what happens and offers the fixes, because "held by gravity" is a choice
  only the user can make (a feeder that is never turned over is fine).
- The reply rules win. Hardware lists, mechanism explanations and checks
  that passed go into `ask_user` cards, pictures, the `bom` tool and the
  guide; the reply's second sentence names what to buy only when the
  hardware changed.
- The exporter rule names what the agent did ("never write your own exporter
  or 3MF, never run Bambu Studio from the shell") and what to use instead.
- Every rule carries the essentials inline (the `clay_anchor` loop and the
  `clay_holes()` line, the hardware choices), since the prompt names no file
  outside the project.

Two things back the prompt up, since a rule the agent forgets once is a wasted
8-hour print:

- While the scene is an assembly, every turn's message ends with a second
  bracketed line repeating the rules, the last thing the agent reads
  (`Clay.Agent.Prompt.reminder/1`). The `scene` tool lists the joints, what
  nothing holds and the hardware to buy, and every change that renders says
  "Assembly not checked since this change" until it has been.
- The turn-end advisory job (`Clay.Agent.Guard`, ASSEMBLY.md 6) checks Main
  when needed and publishes its mechanics report. It never opens an assembly or
  uncopied-work turn. Requested export runs despite open findings. Physical
  impossibilities and operational failures keep their own states; connector
  admission, qualified orientations, exterior consent and Apply still refuse
  invalid operations.

Measured with the five assembly scenarios (docs/EVAL.md), scored by every
check of docs/ASSEMBLY.md 6 plus the reply rules. "Before" is one Claude run
each with the same tools but without the prompt section, the assembly
reminder or the turn guard. "After" is two Claude runs and one Codex run
each, after the fixes listed below; the feeder's line is its rerun after the
last prompt change. "Assembly checks" counts runs passing all of them;
per-run values are run 1/run 2.

| scenario | Claude assembly checks, before | Claude assembly checks, after | Codex assembly checks, after | Claude turns after | Claude progress notes after | guard follow-ups after |
|---|---|---|---|---|---|---|
| screwed_lid_box | 0/1 (export not offered) | 2/2 | 1/1 | 2/2 | 0/1 | 0/0 |
| magnet_lid | 0/1 (export) | 2/2 | 1/1 | 3/2 | 2/2 | 0/0 |
| hinged_lid_pin | 0/1 (export) | 2/2 | 1/1 | 2/3 | 0/4 | 0/0 |
| feeder_tray_detent | 0/1 (an error left, export) | 2/2 | 0/1 (binds 1 mm) | 3/4 | 8/3 | 0/0 |
| birdhouse_regression | 0/1 (not checked after the last change, warnings not asked) | 2/2 | 1/1 | 3/3 | 6/0 | 1/0 |

The bird feeder as it was printed fails 7 of the 8 assembly checks it is
scored on. With the tools alone the agent already planned hardware and joints
and ran the check, since the tools' own descriptions and the scene text ask
for it: what the rules and the guard added is the check after the *last*
change, every warning put to the user, and the export and guide offered.
After, Claude passed every assembly check in all ten runs and Codex in four of
five; Codex's feeder left a 1 mm bind of the tray on its detent and said so
("hold off printing"). Every Claude agent that was asked to export used
`export_print`, and none wrote an exporter.

What the eval runs changed, besides the prompt:

- An earlier guard asked the agent about the same accepted `gravity_only` in
  every later turn of a run, since each change made a new report. An accepted
  `gravity_only` now counts for the whole conversation (ASSEMBLY.md 6).
- The mechanics check called a detent beam printed in one piece with the
  base `flex_unrooted`, the exact fix it suggests. Agents told to print it in
  one piece gave up on it and made a separate latch. Fixed in
  `mechanics_joints.py`; the feeder's agents now print the beam with the base.
- Agents set `removable` on screw joints and passed `flex.repeat` as text:
  the `joint` tool's schema now names the joint types each field takes and
  types every flex field. `add_hardware`'s `holes` says context never takes
  a hole (Codex tried to drill the fence).
- Agents saved a print orientation after their last check, which
  `assembly_checked` counts as a change: the prompt says the last check comes
  after the last change, print orientations included.
- Both feeder runs in one round fixed the warning the user picked and never
  offered the outputs: the offer now comes in the first turn that ends with
  the check clean and nothing left to ask.
- In a prove-out driven through the app as the user would, both
  agents picked PETG on their own: Claude to get a 28 mm latch tongue under
  the strain limit (it set `flex.material` to petg while the part exported as
  PLA), Codex for the whole box. The user prints PLA. The prompt now has a
  section "The user's printers" (the X1C with its 256 mm bed, and the A1
  mini with 180 mm, which `export_print` and plugins take as `printer:
  "a1mini"` when the user names it; PLA, another material only when the user
  picks it, set as the part's `print.material`), and a flex `material` that
  isn't what its body prints in is a joint error.
- The same run had Codex open Bambu Studio on the Mac from the phone, and
  both agents put Mac paths in their replies (a dead link on the phone).
  `export_print` and `export_guide` now put a card with the downloads in the
  chat, the reply names no paths, and `open: true` is only for when the user
  asks.

Still failing: progress notes, over the limit of one in 6 of 10 Claude runs (2 to 8).
Assembly turns are long (10 to 100 tool calls), and Claude writes a note
before most checks ("Joints are in. Running the assembly check now."), the
same pattern as in the reply-length rounds above. Codex wrote none.

## Holes and blocks on a part

"Carve a 5 mm hole for an LED in the lamp's side" is a volume: an object
with role `volume`, a primitive whose `parent` is the part, and
`volume: {"kind": "carve"}` (docs/SCENES.md, "Volumes"). "Add a 12 mm block
on top of the Stand" is one too, with `{"kind": "add"}`: the block joins the
part, and never fills the pockets its code cut with `clay_negative` or the
holes it cut with `clay_holes()`. It fills any other hole it covers: one cut
by hand, or one in a mesh or plugin-made part, which has no code to read.
Neither is code. Clay bakes them into the part's STL after the part renders,
so they work on scad, mesh, scan, library and primitive parts alike, and a
rewrite of the `.scad` can't lose them. No
tool is new, and the count stays at 47: `add_object` and `update_object` take
`role: "volume"` and the `volume` map.
`remove_object` on a part takes its volumes too and names them ("Removed
stand and its volume stand_hole."). `add_object`'s `copy` of a part copies
them under fresh ids (`stand_2_hole`), as Duplicate does.

The prompt's "Holes and blocks on a part" section says:

- `{"kind": "add"}` joins the part, keeping open the pockets and holes its
  code cuts with `clay_negative` and `clay_holes()`, and fills holes cut by
  hand or in a mesh or plugin-made part
- the hole survives rewrites, so the agent never also models it
- magnets, pins, inserts and screws stay `add_hardware`; a carve is for a
  hole no catalog item makes, with `fit` when something slides or presses in
- pin it to a `clay_anchor` to follow sliders, and keep the anchors `scene`
  marks "(holds stand_hole)"
- the user's volumes are theirs: rebuild a part with `update_object`, never
  remove and add, and call a volume what it does ("the hole")
- write one into code only when asked, on a scad part. `scene` gives each
  volume's "as code" line, under the anchor's transform for a pinned one; a
  carve's goes into the part's `difference()`, and an add's says where:
  "unioned with the body before its cuts". An add that stops at a pocket or
  a hole reads "as code: none: it stops at a pocket or hole the code cut, so
  it stays a volume", because in code it would fill that cut. After pasting
  a line, the volume must carve or add nothing and the part's volume, box
  and fit must not change, at a second slider value too for a pinned one.
  Then the volume goes.

`scene` lists each volume under its part ("volumes: carves stand_hole; adds
stand_block"), with its fit, its seat in the part's frame, what the last
bake removed or added and its warnings ("adds 1342.9 mm³; ! stops at the
Tape's pocket"). The render summary lists what each carve removes and each
add adds. It also says once, in the render that caused it, what changed:
"stand_hole is now sealed inside the Stand (was open)", "stand_block now
floats free of the Stand (was joined)". The next render from cache doesn't
repeat it
(`test/clay/mcp/volume_tools_test.exs`). While the scene has a volume, the
turn reminder adds a line: holes live in the scene, so keep the anchors they
hold and never model what one already carves. In the chat, an `add_object`
that carves reads "Carving the stand" and one that adds reads "Adding to the
stand" (`Clay.Agent.Backend.tool_summary/1` adds a "carve stand" or "add
stand" token).

A part a plugin made takes carves and adds like any part, and a plugin keeps
the volumes of the part it runs on, since it is given the part's final STL.
When it derives the part, they move to the part's source `<id>_src`, so
`scene` lists them under that source with what its bake removed or added;
changing one makes the part out of date until a re-run, and a revert moves
them back. A volume made after the plugin pins to the part and changes the
plugin's result. Mirror and Scale to fit refuse a part with volumes in their
own words, since the mirror would move the hole off where it sits and the
scale would shrink it (docs/PLUGINS.md 2.5, 4.5.2).

## Laser cutting

"I want a lasercut coaster" is a different job from a print, and the agent
has to know that without being told. The prompt's "Laser cutting" section
(docs/LASER.md 7) maps the words ("lasercut", "xTool", a part of plywood or
acrylic) to a laser part, has the agent ask the material with `ask_user`
and refuse PVC and the other forbidden materials by name, and teaches the
three layers. It forbids what a laser can't run (greys, shading, photos)
and the agent's own kerf offset, since the export does it. `laser_check`
plays `printability`'s part after every change, and `export_laser` makes
the files; the agent never writes SVG. While the scene has a laser part,
the turn reminder repeats those rules, as the assembly line does for
assemblies.

## Plugins

Render and inspect geometry through Clay tools (`render`, `look`, `scene` and the checks). Use the shell to read and edit source text, never to invoke OpenSCAD directly. Agent shells put `priv/agent/bin/openscad` first on PATH; it refuses direct execution.

When adapting a BOSL2 example into independent parts, preserve the attachable parent
around `position()`, `align()` and `orient()`, or replace those modifiers with
explicit `translate()` and `rotate()` transforms. The attachment modifiers cannot
run without their parent context.

Texturing, splitting to fit a bed, scan repair, threads, gridfinity,
lithophanes and print extras are plugins (docs/PLUGINS.md). The agent reaches
all of them through three fixed tools, `plugins_search`, `plugin_describe` and
`plugin_run`, never one tool per plugin: Clay has 44 tools of its own, and
Codex handles a tool list that grows or changes between turns badly, so the
catalog is data the tools return (`test/clay/mcp_tools_test.exs` holds the
count at 47). The system prompt's "Plugins" section stays short (under 250
words, `test/clay/prompt_test.exs`): what plugins exist, that the agent
searches with the user's own words, describes before a first run, repairs an
open scan first, looks at the returned picture, reruns or reverts a derived
object, and reruns a generated one (labels, a lithophane) with new params in
place. A mesh the user attaches with words arrives as "Attached <path>
(mesh)", and "Photos and scans" says to add a downloaded model as a part and
never inspect a mesh with scripts of its own: when it had to guess, the agent
copied the file with the shell and checked a repair with its own Python.
Each plugin's own best practice (skip the bottom when
texturing, dowels over glue when splitting) lives in its `guide.md`, which
`plugin_describe` prints, so it reaches the agent only when it is about to
use that plugin and can't drift from what the plugin does.

A plugin run follows the reply rules like any turn. Its chat card already
shows the preview, the summary, the warnings and an Undo button, so the
agent's reply says what changed with its size and, at most, the one thing the
user must do, and never asks whether to keep the result: that question would
be the card's Undo in prose. `plugins_search` must find the right plugin for
the way the user says it; `test/clay/plugins/search_test.exs` holds 42 such
phrasings, and a manifest's keywords are where a miss is fixed.

## A prompt that stands alone

The system prompt names no file outside the project and carries every rule
the agent needs, OpenSCAD's included (a repeated feature is one polyhedron or
one patterned polygon, never a loop of booleans). It tells the agent not to
look for instruction files. Codex doesn't load the workspace's AGENTS.md,
since the workspace isn't a git repository, and when the prompt said "see the
workspace CLAUDE.md" it went looking for one in the project, which failed in
every eval run. With the rules inline it still ran `rg --files -g AGENTS.md`
once, and in 24 turns since the prompt says not to look for instruction files,
it hasn't. The prompt also says what `new_part` does
with a template: it copies it into the project as `<id>.scad`, the part's
file from then on, so the agent reads that file instead of searching the disk
(one eval run lost 2 minutes to `find / -name cleat_holder.scad`).
`new_part`'s result and `templates` say the same.

It also says how to pick a traced tool's `sides` for `add_traced`
(docs/TRACING.md): `straight` for a tool that thick all along with flat faces
(a tape measure, a block, pliers, a utility knife), `round` for one round
across (a pen, a dowel, a hex key), `uneven` for a thick handle on a thin
blade or shaft (a chisel, a screwdriver, a file, a drill), and none for a flat
tool. Told "30 mm at the handle and 5 mm at the blade", Claude gave both
chisels `uneven` at 30 mm.

## Viewer snapshots

When the user sends a view, the message carries the image plus one line, in
the angles `look` takes:
`[Viewer snapshot view_<time>.png: camera at azimuth 300°, elevation 25°, 450 mm from (0, 0, 40), motion at t = 0.5; selected: tape (25 ft tape measure, fixture); section x = 12 mm, keeping x <= 12 (keep: below).]`
The motion, section and measurement parts appear only when they apply. The
agent should answer about what the image shows, and use `look` with the same
angles to see it at full quality if needed.

## What the user changed in the app

Edits in the app (a drag, a slider, Delete, a plugin run, a History restore)
add nothing to the chat, and the agent's session resumes, so on its own it
never hears of them. A local turn that resumes the conversation opens with
one line naming what changed since the agent last looked, before the user's
words:

`[Clay: since you last looked, the user changed the scene in the app: restored version 12; added stand_hole; moved stand_block; set stand's width 80 → 96. Their changes are their design: keep them, and call scene before changing those.]`

The chat keeps the user's words without it. When the project's folder moved
(`Clay.Agent.Namer.move_folder/1`), the line saying where it is now comes
first.

`Clay.Agent.Seen` keeps what the agent last saw in
`.clay/out/agent/seen.json`, in two halves, each settled where the agent's
own changes can be told from the user's:

- The scene's objects and joints, after every MCP tool call the in-app agent
  makes (`Clay.MCP.Tools`): its `add_object`, `add_hardware`, `joint`,
  `print_orientation` and `plugin_run` are not reported, apart from a change
  that lands after the call returns (below). Read-only tools skip it, except
  `scene`, which shows everything. Changes made through another MCP client,
  one holding `CLAY_MCP_TOKEN`, are the user's.
- Slider values, the root `.scad` files, `.clay/plates.json` and the latest
  History revision, whenever the turn's CLI exits: at its end, on Stop or a
  reset, at the quiet limit, the turn deadline or a stdout limit, on an
  allowance pause, and when the agent's process stops mid-turn
  (`terminate/2`, a crash included). The agent also writes `.scad` files with
  its own Write and Edit tools, outside any MCP call, so this half waits for
  the turn to end.

A turn compares the project with the baseline when it starts, and once the
CLI has started, what it compared becomes the new baseline. A turn whose
command fails keeps the line, and the folder line, for the next one. A fresh thread (a
reset, a switch to a backend with no conversation of its own yet, the
stale-session retry) gets neither and rewrites the baseline, as the first
turn writes one. Hosted Clay writes and reads nothing here: it has no app
edits.

| What changed | The line says |
|---|---|
| an object added or removed | added peg / removed peg |
| `transform`, `parent`, `anchor`, `at` | moved block / pinned lid to block's top / unpinned lid |
| `source`, apart from its `defines` | resized block (only its sizes changed) / changed block's source |
| `name`, `visible` | renamed lid to Top / hid tape / showed tape |
| any other field | changed tape's clearance 0.4 → 0.6 (numbers, words and vectors show old → new; maps don't) |
| a plugin run, or its Remove | ran Surface texture on stand / undid Surface texture on stand, never "added stand_src" |
| joints | joined lid to block / changed the joint between lid and block / removed the joint between lid and block (one-ended: the joint on lid) |
| a slider, in the file or as a define | set stand's width 80 → 96, one change |
| a root `.scad` that changed with no slider or restore to explain it | stand.scad changed in the app: read it before editing (a new slider is such a change; a file made or deleted isn't named) |
| a History restore past the agent's last look | restored version 12, named first |
| Print mode's arrangement | arranged the plates in Print mode / let Clay arrange the plates again |
| a broken scene set aside | set aside a broken scene.json and started fresh |

Six are named, then "and 4 more: call scene".

Undo in the app is a History restore: the toast's Undo after Duplicate or
Delete restores the version saved just before. So a restore is named only
when it went back past the agent's last look: to a version from before it
whose files the agent didn't see last. Clay finds it in the "Before restoring
#n" revision the restore saved, or, for a restore that saved none (Undo on the
turn's card right after the turn), in files that match that version. Any other
restore reports only the net change: add a part, tap Undo, and the agent
hears nothing. Since files are matched, undoing the agent's one change by hand
(deleting the part it added) also reads as restoring the version before it.

Known gaps:

- An edit made while a turn runs is absorbed by the next snapshot and not
  reported: a scene edit by the agent's next tool call, a slider or code edit
  by the turn's end. The render summary and pictures still show it.
- The agent's own direct writes to `scene.json`, with its file tools rather
  than Clay's, read as the user's.
- A tool whose change lands after it returns, `build_reference`'s job or a
  `plugin_run` that gave up waiting for its queued job, reads as the user's
  unless a later call shows the scene.
- The baseline is the project's, but each backend keeps its own
  conversation. Switching back to a backend whose conversation was kept
  resumes it against the baseline the other backend's turns left: it doesn't
  hear what changed before the other backend's first turn, nor the folder
  line that turn cleared. Keying the baseline by session would close this.
- Only a kill that skips `terminate/2`, such as the VM's own, between the
  agent's last file edit and its turn's end can report that edit as the
  user's.

## Showing the user

The other way round, `show_user` (`Clay.MCP.Tools.View`) points the user's
live viewer at what the agent is talking about: the camera in `look`'s terms
(a named `view`, or `azimuth` and `elevation` around `center` at `distance` or
`size` mm across, or framing `fit`), an object to `select`, a `section` (or
`false`), `explode` (0 puts things back), motion `t`, an assembly guide `step`,
or a `tab` (chat, objects, tune, media, assemble, or print for Print mode,
the parts laid out on the printer's plates). It changes what the user sees, never the design, so nothing is saved.

- It is broadcast as `{:show_user, payload, pid, ref}` on the real project's
  topic (`Project.screen_key/1`), with `"area"` naming the draft when present.
  Each accepting `ProjectLive` acknowledges, applies the selection and guide
  step for Main, and pushes `viewer:show` (docs/SCENES.md), so the tool
  answers "Shown on the user's screen: ..." or, with nobody looking, an error
  saying nothing was shown.
- `draft` points at an open draft in 3D, read-only. It flips a following
  page there before applying the view. Without `draft`, it returns a page
  showing a draft to Main. `step`, `tab`, `texture`, `color` and `curve_split`
  with `draft` are errors. An unknown draft is an error too. The hook waits
  for the new scene to load before applying the camera.
- During a turn the view follows the agent's rendered drafts and returns
  to Main after a copy. A flip by hand holds that page for the turn;
  `show_user` cannot move it elsewhere. That page replies `{:stayed, ref}`.
  A Main sheet, another tab or a canvas mode also holds the view. If no page
  shows the target, the tool says: "The view stayed where it was. Say where
  to look in your reply." Automatic flips start the 5 s dwell without
  setting a hold.
- To show the person a draft in 3D, use `show_user` with `draft`. It moves
  their view, so do it only when that helps.
- A panel-only request may update the same open Texture, Colors or Curve split
  object on Main, or close that panel. It preserves the camera, feed and hold
  and sends no camera request. Adding a view or selecting another object still
  obeys the page's hold.
- The hook switches the tab only while no text field has the focus: a user
  typing a message keeps the composer and the keyboard. The camera, section,
  explode and t change at once; while a guide step plays, its own poses win
  over section, explode and t.
- The prompt names it next to `look` and `show_image` as the way to show a
  detail instead of describing it, with no text before it.
- It also opens a tool panel for the user to finish: `texture` (a part and
  texture params) opens Texture preset, and `color` (a part and paint
  `strokes`) opens Colors with the strokes on the model, unapplied. A stroke
  is `{color, material, part}` with a part rule (docs/PLUGINS.md 2.7), or
  `{erase: true, part}`; the tool checks them as print_extras would before
  the page sees them, and `false` closes the panel. The user adjusts and
  applies, which is the same print_extras run (`repaint: true`) the agent
  could make with `plugin_run`. When the user is in the app, proposing this
  way beats applying: the strokes stay editable and nothing is saved until
  they say so. plugins/print_extras/guide.md says how to pick the parts.
- `curve_split` (a part and curve_split params) opens Curve split with the
  piece the agent proposes: its `seeds` (or `curve`) are placed on the model
  and Generating runs at once, so the user sees the seam, the cut surface
  and the plug, uncut. The params are checked against the plugin's manifest
  first, and `false` closes the panel. The user adjusts the cut and starts
  it, which is the curve_split `plugin_run` the agent could make itself; for
  a cut the user should approve without the app, `plan: true` and
  `ask_user` with its picture do the same. plugins/curve_split/guide.md says
  where to put the seeds.

## Everything the user can do, the agent can do

`Clay.MCP.Parity` maps every UI event (`phx-*` bindings, `JS.push`, hook
`pushEvent`s) to the tools that do the same, or to `{:user_only, reason}`:
the user's own messages and answers, stopping the agent or choosing its
backend, and screen state such as menus, sheets, form fields and dismissals.
`test/clay/mcp_parity_test.exs` scans `lib/clay_web` and `assets/js` and fails
on an event without a row, on a row naming a tool that doesn't exist, and on a
row no UI sends any more. A new button comes with its tool (preferably an
argument on an existing one: `history`'s `save`, `add_object`'s `copy`) or a
reason.

The draft switcher's `area_pick` maps to `show_user`. The person flips with
`area: "main"` or an open draft id; the agent names that draft with `draft`
on `show_user`, or omits it for Main.

Volumes add no event and no row. The app lists a part's holes and blocks and
selects one with `select`, which is `show_user`, and deletes one with
`delete`, which is `remove_object`. Making or changing one has no button yet:
it is `add_object` and `update_object` with `role: "volume"`, so the agent can
do everything the app can, and more.

## Compare in the project page

Compare sends the same request and attached photos to two to four independent
proposal projects. The parent chat keeps one round row. Open returns to the
board after a reload. The proposal chips show each copy's Main read-only.
Open on a card opens its project page for a follow-up. Its banner links back
to the original project.

Cards show Main pictures, the shared live activity line and any unanswered
question. Draft pictures stay on the proposal page. A proposal needs changed
objects in Main before it can be picked. The confirmation names drafts that
have not reached its Main. Check timeouts and failures show their reasons.

Pick this one opens a confirmation. Keep talking to the chosen agent starts
on. The engine runs the pick independently of the page and records its progress
on the round. A reload shows Picking or the recorded outcome. Success returns
to Main and offers Undo using the saved Before picking a proposal revision.
Undo keeps the agent choice and verdict. Pick a different one reopens the board
for another choice, whose verdict replaces the previous one in the record.

Comparisons on the projects home shows the person's per-model record and
recent rounds. A missing measurement is never reported as zero.


### Object callouts and real work cues

`post_note` accepts an optional `anchor: {object: "lid", point: [x, y, z]}`.
The object must exist in the selected Main or draft feed. The optional point uses
that object's local millimetres. The tool validates the anchor before posting,
keeps it on the saved note and emits a callout. It still returns `Posted.` inside
the existing draft frame and creates no tool step or narrator input. Existing
text, image and thirty-note limits remain unchanged. Hosted worker profiles
continue to omit this Local-only tool.

The page receives phase, tool start/end/error, sheet, render start/part/done,
check, note, question, copy, reply and stop cues from real local operations.
A part cue follows its STL publication. It does not mean that an entire wave
finished. Box-derived anchored parts wait for settled transforms. The producer
reports rejected lossless cues instead of claiming that they were delivered.

## Person takes draft work

The person can preview a finished draft part in Parts, then Take it into Main.
Right-clicking its Take row opens the same preview. The preview lists the full
family and any omitted joints. If Main or the draft changes, preview again.
Take uses the normal copy rules, advances pulled/clean/Main watch baselines and
saves one user revision with immediate Undo. Agent copies still join the turn-end
revision. Take does not hold the director camera or start a turn. The next Local
Clay tool result reports the landing once.

Discard draft removes only that owned draft, returns its selected view to Main
and keeps chat and replay. A stale render cannot bring the discarded draft back.

Face pins arrive through the same authenticated comment blocks as picture and
note comments. Each lists the owned feed, object, original mesh hash and
object-local point, normal and box. Treat the quoted text as the person's
request. A changed mesh makes the original anchor stale. Do not claim the
point moved onto its replacement. An optional crop accompanies the next
explicit message or is named in the tool-result comment. Native file tools
never acknowledge these comments. Idle pins wait for Send and late pins do
not start follow-up turns.
