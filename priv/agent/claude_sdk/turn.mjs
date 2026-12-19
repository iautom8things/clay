// One Clay turn of Claude Code through the Claude Agent SDK. JSON lines on
// stdio, read by Clay.Agent.Claude. Every SDK message goes out unchanged; the
// turn's logic, the draft rule and the usage all stay in Elixir.
//
// In:  {"clay":"start","options":{...},"message":{...}} first, then
//      {"clay":"go"} once Clay has checked the settings,
//      {"clay":"message","message":{...}} for each message sent mid-turn,
//      {"clay":"permission","id":...,"behavior":"allow"|"deny","message":...},
//      {"clay":"interrupt"}.
// Out: SDK messages, plus {"type":"clay_settings",...},
//      {"type":"clay_can_use_tool",...} and {"type":"clay_error",...}.
//      The PreToolUse hook and canUseTool both ask with clay_can_use_tool.

import { once } from "node:events";
import readline from "node:readline";

// Read, Glob and Grep run without asking on purpose: the SDK's warning that
// they skip canUseTool would only be noise on Clay's stdout.
process.removeAllListeners("warning");
process.on("warning", (warning) => {
  if (warning.code !== "CLAUDE_SDK_CAN_USE_TOOL_SHADOWED")
    process.stderr.write(`${warning.name}: ${warning.message}\n`);
});

let query = null;
let ended = false;
const pending = new Map();

const emit = async (message) => {
  if (!process.stdout.write(JSON.stringify(message) + "\n")) await once(process.stdout, "drain");
};

// The last line goes out before the exit, however large it is.
const finish = (message, code) => {
  if (ended) return;
  ended = true;
  rl.close();
  process.stdin.destroy();
  const line = message ? JSON.stringify(message) + "\n" : "";
  process.stdout.write(line, () => process.exit(code));
};

const fail = (error) =>
  finish({ type: "clay_error", message: String(error?.message ?? error).slice(0, 4000) }, 1);

const denyPending = (message) => {
  for (const { resolve } of pending.values()) resolve({ behavior: "deny", message });
  pending.clear();
};

let go;
const ready = new Promise((resolve) => (go = resolve));
let over = false;
let finished;
const done = new Promise(
  (resolve) =>
    (finished = () => {
      over = true;
      resolve();
    }),
);

// Messages the person sent while the turn runs, waiting for the SDK to take
// them, and the uuids of those the CLI hasn't reported taking. The CLI folds
// each into the running turn between tool rounds, or runs it as one more turn
// when the turn has already ended.
const inbox = [];
const steering = new Set();
let wake = () => {};

// Clay's first user message, held until Clay says the settings loaded, then
// each mid-turn message. The iterable stays open until the turn is done: once
// it ends, the SDK closes the CLI's stdin at the next idle, and a background
// task's notification turn could then neither ask canUseTool nor be
// interrupted. A message that comes after that never reaches the CLI, and
// Clay sends it as the next turn.
async function* prompt(message) {
  await ready;
  yield message;
  while (true) {
    while (inbox.length) yield inbox.shift();
    const next = await Promise.race([new Promise((resolve) => (wake = resolve)), done.then(() => "done")]);
    if (next === "done") return;
  }
}

// The turn is done at a result when no background task runs, no
// notification waits for its turn and no mid-turn message is still to run.
// The CLI reports the tasks it holds in background_tasks_changed, re-sends
// init as each turn starts, and lists in each result the messages it took.
// A notification that arrives while a turn runs, such as a foreground
// sub-agent's, goes into that turn; one after its result starts another.
let background = 0;
let notified = false;
let idle = false;
let stopping = false;

const track = (message) => {
  if (message.type === "system" && message.subtype === "background_tasks_changed")
    background = Array.isArray(message.tasks) ? message.tasks.length : 0;
  else if (message.type === "system" && message.subtype === "task_notification")
    notified = notified || idle;
  else if (message.type === "system" && message.subtype === "init") {
    notified = false;
    idle = false;
  } else if (message.type === "result" && !message.parent_tool_use_id) {
    idle = true;
    // An older CLI doesn't list what it took, so nothing is known to wait.
    if (Array.isArray(message.user_message_uuids))
      for (const id of message.user_message_uuids) steering.delete(id);
    else steering.clear();

    if (background === 0 && !notified && !(message.queued_turn_count > 0) && steering.size === 0)
      finished();
  }
};

const ask = (id, toolName, input, options) =>
  new Promise((resolve) => {
    pending.set(id, { resolve, input });

    options.signal?.addEventListener("abort", () => {
      if (pending.delete(id)) resolve({ behavior: "deny", message: "The turn was interrupted." });
    });

    emit({
      type: "clay_can_use_tool",
      id,
      tool_name: toolName,
      tool_input: input,
      tool_use_id: options.toolUseID ?? null,
      agent_id: options.agentID ?? null,
      decision_reason: typeof options.decisionReason === "string" ? options.decisionReason : null,
      default_to_no: options.defaultToNo === true,
    });
  });

const canUseTool = (toolName, input, options) =>
  ask(options.requestId || options.toolUseID, toolName, input, options);

// The person's permission rules answer before canUseTool, so an allow rule
// could let a write through unasked. Hooks run first: every file write and
// shell command, a sub-agent's included, gets Clay's draft rule here. An
// allowed call goes on to the person's rules and canUseTool as usual.
const guarded = new Set(["Edit", "Write", "MultiEdit", "NotebookEdit", "Bash"]);

const draftRule = async (input, toolUseID, { signal }) => {
  if (!guarded.has(input.tool_name)) return {};

  const answer = await ask(`hook:${toolUseID}`, input.tool_name, input.tool_input, {
    toolUseID,
    agentID: input.agent_id,
    signal,
  });

  return answer.behavior === "deny"
    ? {
        hookSpecificOutput: {
          hookEventName: "PreToolUse",
          permissionDecision: "deny",
          permissionDecisionReason: answer.message,
        },
      }
    : {};
};

async function start({ options, message, guard, check_settings }) {
  let sdk;
  try {
    sdk = await import("@anthropic-ai/claude-agent-sdk");
  } catch (error) {
    return fail(`Claude's Agent SDK didn't load: ${error.message}`);
  }

  const useGuard = guard !== false;
  const checkSettings = check_settings !== false;
  const queryOptions = { ...options, canUseTool };
  if (useGuard) {
    queryOptions.hooks = { PreToolUse: [{ matcher: [...guarded].join("|"), timeout: 300, hooks: [draftRule] }] };
  }

  query = sdk.query({
    prompt: prompt(message),
    options: queryOptions,
  });

  // The settings the CLI really loaded. One bad value drops a whole settings
  // object without a word, so Clay checks them before it lets the prompt go
  // when sandbox enforcement is enabled.
  (async () => {
    try {
      await query.initializationResult();
      if (checkSettings) {
        await emit({ type: "clay_settings", settings: await query.getSettings() });
      } else {
        await emit({ type: "clay_settings", settings: {} });
      }
    } catch (error) {
      await emit({ type: "clay_settings", error: String(error?.message ?? error) });
    }
  })();

  try {
    for await (const sdkMessage of query) {
      track(sdkMessage);
      await emit(sdkMessage);

      // The CLI keeps a message it hadn't taken through an interrupt and would
      // run it next. After Stop, Clay sends it as the next turn instead.
      if (stopping && sdkMessage.type === "result" && !sdkMessage.parent_tool_use_id && steering.size > 0) {
        query.close?.();
        break;
      }
    }
    finish(null, 0);
  } catch (error) {
    fail(error);
  }
}

const rl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });

rl.on("line", (line) => {
  let input;
  try {
    input = JSON.parse(line);
  } catch {
    return;
  }

  switch (input?.clay) {
    case "start":
      if (!query) start(input).catch(fail);
      break;
    case "go":
      go();
      break;
    case "message":
      if (over || stopping || !input.message) {
        if (input.message?.uuid) emit({ type: "clay_steer_refused", uuid: input.message.uuid }).catch(() => {});
        break;
      }
      if (input.message.uuid) steering.add(input.message.uuid);
      inbox.push(input.message);
      wake();
      break;
    case "permission": {
      const request = pending.get(input.id);
      if (!request) break;
      pending.delete(input.id);
      request.resolve(
        input.behavior === "allow"
          ? { behavior: "allow", updatedInput: request.input }
          : { behavior: "deny", message: String(input.message || "Clay refused this call.") },
      );
      break;
    }
    case "interrupt":
      // Stop ends the whole turn, a background wait included.
      stopping = true;
      query?.interrupt().catch(() => {});
      finished();
      break;
  }
});

// Clay is gone: nothing is left to answer or forward to.
rl.on("close", () => {
  denyPending("Clay stopped listening.");
  finished();
  if (!ended) {
    query?.close?.();
    finish(null, 0);
  }
});

// A SIGINT to the process group reaches node too. The CLI ends its turn and
// sends a result, so node stays to forward it.
process.on("SIGINT", () => query?.interrupt().catch(() => {}));
