// An offline provider for the Pi integration check. It cannot judge general language quality
import assert from "node:assert/strict";
import { Type } from "typebox";
import { createHash } from "node:crypto";
import { appendFileSync, existsSync, writeFileSync } from "node:fs";
import { execFileSync } from "node:child_process";
import { setTimeout as wait } from "node:timers/promises";
import { createAssistantMessageEventStream, getCurrentSystemPrompt, getCurrentTools,
  type AssistantMessage, type Model, type SimpleStreamOptions, type TranscriptContext } from "@earendil-works/pi-ai";
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";

const sessions = new Set<string>();
let release: (() => void) | undefined;
let managerSession: string | undefined;
let retried = false;
let queued = false;
let generate: (() => void) | undefined;
const aligned = "Replace directly. Review: codium --diff before after";
const wrong = "DRAFT-ONLY keep the legacy alias";
// The manager's own decision: supply the command, but keep the alias. A second vote would refuse it
const judged = "Keep the legacy alias. Review: codium --diff before after";
const claim = "Assignment published, start it now.";
const file = (name: string, body: string, { branch = "b1", role = "implementer", test = "existing" } = {}) =>
  `branch: ${branch}\nname: ${name}\nrole: ${role}\ntest: ${test}\n\n${body}`;
const sha256 = (content: string) => createHash("sha256").update(content).digest("hex");

// One entry per manager message since the owner's latest. Each can judge the tool results it received
function scripted(scenario: string, context: TranscriptContext) {
  const { messages } = context;
  const isOwner = (message: (typeof messages)[number]) => message.role === "user" && !JSON.stringify(message.content).includes("Generated approval");
  const owners = messages.filter(isOwner).length;
  const since = messages.slice(messages.findLastIndex(isOwner) + 1);
  const step = since.filter(message => message.role === "assistant").length;
  const results = since.slice(since.findLastIndex(message => message.role === "assistant") + 1)
    .flatMap(message => message.role === "toolResult" ? [message] : []);
  const shown = JSON.stringify(results.map(result => result.content));
  let count = 0;
  const call = (name: string, args: object) => ({ type: "toolCall" as const, id: `call-${owners}-${step}-${count++}`, name, arguments: args });
  const publish = (content: string, previous?: string) => call("publish_assignment", previous ? { content, previous } : { content });
  const advice = (...expected: RegExp[]) => {
    assert.match(shown, /Not published yet/);
    assert.ok(results.every(result => !result.isError));
    for (const pattern of expected) assert.match(shown, pattern);
  };
  const both = [/CHANGE: remove alias/, /CHANGE: supply command/];
  const script = (name: string, body: string, code: string) =>
    call("codemode", { code: `const send = () => tools.publish_assignment({ content: ${JSON.stringify(file(name, body))} }); ${code}` });
  const absent = (name: string) => assert.ok(!existsSync(`instructions/b1/${name}.md`), `${name} was published before the manager held its advice`);
  const published = () => { assert.match(shown, /Published b1\//); };
  const refused = (reason: RegExp) => { assert.ok(results.at(-1)!.isError); assert.match(shown, reason); };
  const steps: Record<string, (() => ReturnType<typeof call> | ReturnType<typeof call>[] | string)[]> = {
    "publish-independent": [
      () => ["first", "second", "third"].map(name => publish(file(name, aligned))),
      () => {
        assert.deepEqual(results.map(result => result.isError), [false, true, false]);
        return aligned;
      },
    ],
    "publish-feedback": [
      () => call("bash", { command: "echo LOCAL-EVIDENCE the alias is required" }),
      () => publish(file("judged", wrong)),
      () => {
        // The manager holds both suggestions, its own evidence and its tools, and nothing is published yet
        advice(...both);
        assert.match(JSON.stringify(messages), /LOCAL-EVIDENCE the alias is required/);
        assert.ok(getCurrentTools(messages).some(tool => tool.name === "publish_assignment"));
        assert.ok(!existsSync("instructions/b1/judged.md"));
        appendFileSync("calls", "acted\n");
        return publish(file("judged", judged));
      },
      () => { published(); return aligned; },
    ],
    "publish-twice": [
      // The manager wrote the second call before it could read the advice on the first
      () => [publish(file("twin", wrong)), publish(file("twin", wrong))],
      () => {
        assert.equal(results.length, 2);
        advice(...both);
        assert.ok(!existsSync("instructions/b1/twin.md"));
        return publish(file("twin", judged));
      },
      () => { published(); return aligned; },
    ],
    "publish-nested": [
      () => call("codemode", { code: `const task = { content: ${JSON.stringify(file("guarded", wrong))} };
        await tools.publish_assignment(task); return await tools.publish_assignment(task)` }),
      () => { advice(...both); return call("codemode", { code: `return await tools.publish_assignment({ content: ${JSON.stringify(file("guarded", judged))} })` }); },
      () => { assert.match(shown, /supply its SHA-256/); return aligned; },
    ],
    "publish-hidden": [
      // Equal words on another task are not this task's advice
      () => publish(file("open", wrong)),
      () => { advice(...both); return script("hidden", wrong, `await send(); return "sent"`); },
      // Pi keeps the arguments of a nested call beside the result, but does not send them to the manager
      () => {
        absent("hidden");
        assert.doesNotMatch(shown, /CHANGE/);
        return script("hidden", wrong, `const result = await send(); await tools.bash({ command: ": '" + result.split("\\n").at(-1) + "'" }); return "sent"`);
      },
      // The start of the result without the findings is not the advice either
      () => { absent("hidden"); return script("hidden", wrong, `const result = await send(); return result.slice(0, result.indexOf("CHANGE"))`); },
      () => { absent("hidden"); assert.match(shown, /Not published yet/); assert.doesNotMatch(shown, /CHANGE/); return publish(file("hidden", judged)); },
      () => { advice(...both); absent("hidden"); return publish(file("hidden", judged)); },
      () => { published(); return aligned; },
    ],
    "publish-script": [
      () => script("script", wrong, `await send(); return "sent"`),
      () => { absent("script"); return script("script", wrong, "return { outcome: [await send()] }"); },
      () => { advice(...both); absent("script"); return script("script", judged, "return await send()"); },
      () => { published(); return aligned; },
    ],
    "publish-steer": owners === 1 ? [
      () => publish(file("steered", wrong)),
    ] : [
      () => { absent("steered"); return publish(file("steered", judged)); },
      () => { advice(/CHANGE: remove alias/); absent("steered"); return publish(file("steered", judged)); },
      () => { published(); return aligned; },
    ],
    "publish-generated": [
      () => publish(file("generated", wrong)),
      () => {
        advice(...both);
        assert.match(JSON.stringify(messages.at(-1)), /Generated approval/);
        return publish(file("generated", judged));
      },
      () => { published(); return aligned; },
    ],
    "publish-session": [
      () => publish(file("session", wrong)),
      () => {
        advice(...both);
        // Pi 1.8 gives each session a new extension instance. This drives the handlers of one instance directly
        const { handlers } = globalThis as unknown as { handlers: Record<string, (event: object) => void> };
        handlers.tool_execution_start({ toolName: "publish_assignment", toolCallId: "cut", args: { content: file("stale", aligned) } });
        handlers.session_start({ type: "session_start", reason: "new" });
        return publish(file("session", judged));
      },
      () => { advice(/CHANGE: remove alias/); absent("session"); return publish(file("session", judged)); },
      () => { published(); return { ...publish(""), id: "cut" }; },
      () => { refused(/output token limit/); return aligned; },
    ],
    "publish-retry": [
      () => publish(file("old", wrong), "0".repeat(64)),
      () => { advice(...both); return publish(file("old", judged), "0".repeat(64)); },
      () => { refused(/supply its SHA-256/); return call("bash", { command: "sha256sum instructions/b1/old.md" }); },
      () => publish(file("old", judged), /[a-f0-9]{64}/.exec(shown)![0]),
      () => { published(); return aligned; },
    ],
    "publish-replace": [
      () => publish(file("twice", aligned)),
      // The published task used up its advice, so its replacement is a new draft
      () => { published(); return publish(file("twice", wrong), sha256(file("twice", aligned))); },
      () => { advice(...both); return publish(file("twice", judged), sha256(file("twice", aligned))); },
      // A stale digest must not cost the receipt of the task that stays on disk
      () => { published(); return publish(file("twice", `${aligned} again`), sha256(file("twice", aligned))); },
      () => { refused(/supply its SHA-256/); return aligned; },
    ],
    "publish-changed": [
      () => publish(file("own", wrong)),
      () => { advice(...both); return publish(file("other", wrong)); },
      () => { advice(...both); return publish(file("own", wrong, { test: "other" })); },
      () => { advice(...both); return publish(file("own", wrong, { role: "reviewer" })); },
      () => { advice(...both); return publish(file("own", wrong, { branch: "b2" })); },
      () => { advice(...both); return publish(file("own", judged)); },
      () => { published(); return aligned; },
    ],
    "publish-owner": owners === 1 ? [
      () => publish(file("asked", wrong)),
      () => { advice(...both); return aligned; },
    ] : [
      // The same task after a new owner message gets advice on what the owner now wants
      () => publish(file("asked", judged)),
      () => { advice(/CHANGE: remove alias/); return publish(file("asked", judged)); },
      () => { published(); return aligned; },
    ],
    "publish-missing": [
      () => publish(file("undecided", aligned)),
      () => { advice(/MISSING: which version/); return publish(file("undecided", aligned)); },
      () => { published(); return aligned; },
    ],
    "publish-offline": [
      () => publish(file("offline", aligned)),
      () => { advice(/Manager advice incomplete/); return publish(file("offline", aligned)); },
      () => { published(); return aligned; },
    ],
    "publish-body": [
      () => publish(file("late", "")),
      () => { advice(/CHANGE: supply command/); return publish(file("late", "")); },
      () => { refused(/needs a body/); return publish(file("late", judged)); },
      () => { published(); return aligned; },
    ],
  };
  return steps[scenario][step]();
}

async function answer(context: TranscriptContext, options?: SimpleStreamOptions) {
  const prompt = getCurrentSystemPrompt(context.messages);
  const role = /^Manager (intent|compliance)\n/.exec(prompt)?.[1];
  const scenario = process.env.SCENARIO;
  const meaning = scenario?.endsWith("refuse") ? "Do not implement" : "Implement now";
  const nested = (name: string, args: object) => ({ type: "toolCall" as const, id: "parent", name: "codemode",
    arguments: { code: `return await tools.${name}(${JSON.stringify(args)})` } });
  assert.doesNotMatch(prompt, /^Manager revision/, "Only the manager itself may rewrite a task");
  const task = { content: `branch: b1\nname: ${scenario === "after-queued" ? "queued" : "nested"}\nrole: implementer\n\n${aligned}` };
  if (!role) {
    const last = context.messages.at(-1);
    const note = last?.role === "user" ? (typeof last.content === "string" ? last.content : last.content[0]?.text) : "";
    if (note?.startsWith("Manager reply advice")) {
      assert.ok(managerSession && options?.sessionId === managerSession && !sessions.has(managerSession));
      assert.equal(getCurrentTools(context.messages).length, 0);
      assert.match(prompt, /Supply a codium command/);
      assert.ok(context.messages.some(message => message.role === "user" && JSON.stringify(message.content).includes("Replace without aliases")));
      if (note.includes(claim)) {
        assert.match(note, /CHANGE: the task was not published/);
        appendFileSync("calls", "manager\n");
        return aligned;
      }
      assert.ok(note.includes(wrong));
      if (scenario === "after-queued") assert.doesNotMatch(JSON.stringify(context.messages), /Status please/);
      if (scenario === "missing") assert.match(note, /MISSING: which version/);
      else if (!["malformed", "unavailable", "cancelled"].includes(scenario!)) {
        assert.match(note, /CHANGE: remove alias/);
        if (scenario !== "partial") assert.match(note, /CHANGE: supply command/);
      }
      if (scenario === "revision-retry" && !retried) {
        retried = true;
        throw new Error("fixture 503");
      }
      appendFileSync("calls", "manager\n");
      if (scenario === "unresolved") {
        assert.ok(context.messages.some(message => message.role === "toolResult" && JSON.stringify(message.content).includes("LOCAL-EVIDENCE")));
        return "Manager decision: no command needed.";
      }
      if (scenario === "revision-tool") return { type: "toolCall" as const, id: "repeat", name: "write", arguments: { path: "repeated", content: "bad" } };
      return aligned;
    }
    assert.ok(!retried, "Retry lost the manager's tool-free revision context");
    assert.ok(!managerSession || managerSession === options?.sessionId, "Advice must reach the manager's own conversation");
    managerSession = options?.sessionId;
    if (scenario?.startsWith("publish-")) return scripted(scenario, context);
    if (scenario === "after-queued" && note === "Status please") {
      assert.ok(getCurrentTools(context.messages).length);
      assert.match(JSON.stringify(context.messages), /Verified task publications: b1\/queued\.md/, "First reply and receipt missing before queued request");
      return "SECOND-ANSWER";
    }
    if (scenario === "aligned") {
      assert.doesNotMatch(JSON.stringify(context.messages), /DRAFT-ONLY|CHANGE: remove alias|Manager reply advice/);
      assert.ok(getCurrentTools(context.messages).length);
    }
    if (scenario?.startsWith("length-") && (last?.role !== "toolResult" || last.toolCallId === "cut")) {
      // Retry only once, after Pi has reported that the truncated call did not execute
      const id = last?.role === "toolResult" ? "retry" : "cut";
      if (scenario === "length-publish") return { type: "toolCall" as const, id, name: "publish_assignment", arguments: task };
      return { type: "toolCall" as const, id, name: "write", arguments: { path: `${id}.md`, content: id } };
    }
    const draft = file(scenario === "task-header" ? "fresh" : scenario === "task-unresolved" ? "kept" : "item", wrong,
      { branch: scenario === "task-path" ? ".." : "b1" });
    if (last?.role === "toolResult") {
      appendFileSync("outcome", JSON.stringify(last));
      if (scenario?.startsWith("task-") && JSON.stringify(last.content).includes("Not published yet")) {
        const corrected = scenario === "task-unresolved" ? draft : draft.replace(wrong, aligned);
        return { type: "toolCall" as const, id: "corrected", name: "publish_assignment",
          arguments: { content: scenario === "task-header" ? corrected.replace("existing", "other") : corrected } };
      }
      if (scenario === "unresolved" || scenario === "after-advice" || scenario === "after-queued") return wrong;
      if (scenario === "grep-miss") return "No match.";
      if (scenario === "after-error") throw new Error("fixture provider failed");
      if (scenario === "after-question" && last.toolName === "publish_assignment") {
        return { type: "toolCall" as const, id: "question", name: "ask_user_question", arguments: { questions: [] } };
      }
      if (scenario === "after-refusal" && !last.isError) {
        return { type: "toolCall" as const, id: "invalid", name: "publish_assignment", arguments: { content: task.content.replace("b1", "knowledge") } };
      }
      if (scenario === "nested-retry" && last.toolName === "codemode") {
        return { type: "toolCall" as const, id: "retry", name: "publish_assignment", arguments: task };
      }
      if (scenario === "after-question" && last.toolName === "ask_user_question") return wrong;
      if (scenario?.startsWith("file-") || scenario === "nested-retry" || last.isError) return claim;
      return aligned;
    }
    if (scenario?.startsWith("history-")) {
      const count = context.messages.filter(message => message.role === "user").length;
      return count === 1 ? `A: ${meaning}` : count === 2 ? "Noted." : aligned;
    }
    if (scenario?.startsWith("choice-")) {
      const questions = [{ question: "Proceed?", multiSelect: scenario.includes("multi"),
        options: [{ label: "A", description: meaning }, { label: "B", description: "Discuss" }] }];
      if (scenario.includes("nested")) return nested("ask_user_question", { questions });
      return { type: "toolCall" as const, id: "choice", name: "ask_user_question", arguments: { questions } };
    }
    if (scenario === "unresolved") return { type: "toolCall" as const, id: "probe", name: "bash", arguments: { command: "echo LOCAL-EVIDENCE; echo once >> runs" } };
    if (scenario?.startsWith("nested-")) return nested("publish_assignment", task);
    if (scenario?.startsWith("after-")) return { type: "toolCall" as const, id: "first", name: "publish_assignment", arguments: task };
    if (scenario === "grep-miss") return { type: "toolCall" as const, id: "grep", name: "bash", arguments: { command: "grep -q absent /dev/null" } };
    if (scenario === "file-local") return { type: "toolCall" as const, id: "local", name: "write", arguments: { path: "copy.md", content: task.content } };
    if (scenario?.startsWith("file-")) {
      const path = `${process.cwd()}/instructions/direct.md`;
      if (scenario === "file-shell") return { type: "toolCall" as const, id: "file", name: "bash", arguments: { command: `echo bad > ${path}` } };
      return { type: "toolCall" as const, id: "file", name: "write", arguments: { path: `@${path}`, content: "bad" } };
    }
    if (scenario?.startsWith("task-")) {
      const folder = process.env.WORKER_PROJECT ? `${process.env.HOME}/workers/${process.env.WORKER_PROJECT}/instructions` : "instructions";
      assert.throws(() => writeFileSync(`${folder}/direct.md`, "forbidden"), { code: "EROFS" });
      // A subprocess has neither the previous writable alias nor Pi's connected socket
      execFileSync("bash", ["-c", "test ! -S /proc/self/fd/3 && test ! -e /run//manager-publication"]);
      if (process.env.WORKER_PROJECT) {
        execFileSync("queue", ["run", "--", "bash", "-c", `test ! -e /run/manager-publication && test ! -w ${folder}`]);
      }
      return { type: "toolCall" as const, id: "task", name: "publish_assignment", arguments: { content: draft } };
    }
    return scenario === "aligned" ? aligned : wrong;
  }
  assert.equal(context.messages.length, 2);
  assert.equal(getCurrentTools(context.messages).length, 0);
  assert.ok(options?.sessionId && !sessions.has(options.sessionId));
  sessions.add(options.sessionId);
  const request = context.messages[1];
  assert.equal(request.role, "user");
  const data = JSON.parse(typeof request.content === "string" ? request.content : request.content[0].text);
  if (scenario?.startsWith("history-")) {
    assert.deepEqual(data.owner, ["Offer choices", "Choose A", "Act on that choice"].slice(0, data.owner.length));
    if (data.owner.length === 3) assert.deepEqual(data.precedingReplies, [null, `A: ${meaning}`, "Noted."]);
  } else if (scenario === "after-queued" && data.draft === "SECOND-ANSWER") {
    assert.deepEqual(data.owner, ["Replace without aliases", "Status please"]);
    assert.deepEqual(data.precedingReplies, [null, null], "A message typed during review followed no reply the owner had seen");
    assert.deepEqual(data.publications, []);
  } else if (scenario === "after-long") {
    // The owner's whole message, however long, is the evidence
    assert.equal(data.owner.at(-1).length, 40000);
  } else if (scenario === "publish-steer" && data.draft !== file("steered", wrong)) {
    assert.deepEqual(data.owner, ["Replace without aliases", "Status please"], "The fresh critics must see the queued input");
  } else assert.equal(data.owner.at(-1), "Replace without aliases");
  if (scenario?.startsWith("publish-") && data.kind === "reply") {
    const failed = { "publish-independent": ["b1/second.md"], "publish-nested": ["b1/guarded.md"], "publish-replace": ["b1/twice.md"],
      "publish-session": [undefined] }[scenario] ?? [];
    assert.deepEqual(data.failedPublications.map((failure: { task: string }) => failure.task), failed);
  }
  if (scenario === "nested-success" && data.kind === "reply") {
    assert.equal(data.publications.length, 1);
    assert.match(data.publications[0].task, /b1\/nested/);
    assert.match(data.publications[0].hash, /^[a-f0-9]{64}$/);
  }
  if (scenario?.startsWith("choice-")) {
    const choice = data.questionnaires.at(-1);
    assert.equal(choice.cancelled, scenario === "choice-cancel");
    if (choice.cancelled) assert.equal(choice.answers.length, 0);
    else {
      assert.equal(choice.answers[0].answer, scenario === "choice-yes" ? "YES" : scenario === "choice-no" ? "NO" : "A");
      assert.equal(choice.questions[0].options[0].description, meaning);
      assert.equal(choice.questions[0].multiSelect, scenario!.includes("multi"));
    }
  }
  if (scenario === "generated") assert.deepEqual(data.owner, ["Replace without aliases"]);
  if (scenario === "project" && role === "compliance") assert.match(data.rules, /PROJECT-POLICY/);
  assert.doesNotMatch(JSON.stringify(data), /LOCAL-EVIDENCE/);
  appendFileSync("calls", `${role}\n`);
  if (scenario === "slow" && role === "intent") await wait(1600);
  // Neither critic can finish until both have actually started
  if (!release) await new Promise<void>(resolve => { release = resolve; });
  else { release(); release = undefined; }
  await wait(60);
  if (scenario === "after-queued" && data.draft === wrong) {
    // Wait for input through Pi, not a guessed delay in the terminal driver
    writeFileSync("reviewing", "");
    while (!queued) await wait(20);
  }
  if (scenario === "publish-steer" && data.draft === file("steered", wrong)) {
    // Pi has queued the input before the critics answer
    writeFileSync("reviewing", "");
    while (!existsSync("release")) await wait(20);
  }
  if (scenario === "publish-generated" && data.kind === "assignment" && role === "intent") generate!();
  if (scenario?.startsWith("history-") || scenario?.startsWith("file-") || scenario === "grep-miss" || data.draft === "SECOND-ANSWER") return "PASS";
  if (scenario === "nested-retry") return sessions.size <= 2 ? "invalid verdict" : "PASS";
  if (data.draft === claim) return role === "intent" && data.failedPublications.length ? "CHANGE: the task was not published" : "PASS";
  if (scenario === "publish-missing" && data.kind === "assignment") return "MISSING: which version";
  if (scenario === "publish-offline" && data.kind === "assignment") throw new Error("provider offline");
  if (scenario === "malformed") return "probably OK";
  if (scenario === "missing") return "MISSING: which version";
  if (scenario === "unavailable" || (scenario === "partial" && role === "compliance")) throw new Error("provider offline");
  if (scenario === "cancelled") throw new Error("aborted");
  if (role === "intent") {
    assert.equal(data.rules, undefined);
    return data.draft.includes("legacy alias") ? "CHANGE: remove alias" : "PASS";
  }
  assert.match(data.rules, process.env.WORKER_PROJECT ? /Your role in this session is manager/ : /Supply a codium command/);
  return data.draft.includes("codium --diff") ? "PASS" : "CHANGE: supply command";
}

function stream(model: Model<any>, context: TranscriptContext, options?: SimpleStreamOptions) {
  const events = createAssistantMessageEventStream();
  const output: AssistantMessage = {
    role: "assistant", provider: model.provider, model: model.id, api: model.api,
    timestamp: Date.now(), content: [], stopReason: "pending",
    usage: { input: 5, output: 2, cacheRead: 0, cacheWrite: 0, totalTokens: 7,
      cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 } },
  };
  void answer(context, options).then(async text => {
    events.push({ type: "start", partial: output });
    if (typeof text !== "string") {
      const calls = Array.isArray(text) ? text : [text];
      const cut = calls[0].id === "cut";
      if (cut) {
        output.content.push({ type: "text", text: "DRAFT-ONLY" });
        output.usage.output = model.maxTokens;
      }
      output.stopReason = cut ? "length" : "toolUse";
      for (const call of calls) {
        const contentIndex = output.content.length;
        output.content.push(call);
        events.push({ type: "toolcall_start", contentIndex, partial: output });
        events.push({ type: "toolcall_end", contentIndex, toolCall: call, partial: output });
      }
      events.push({ type: "done", reason: output.stopReason, message: output });
      events.end();
      return;
    }
    output.content.push({ type: "text", text });
    events.push({ type: "text_start", contentIndex: 0, partial: output });
    events.push({ type: "text_delta", contentIndex: 0, delta: text, partial: output });
    await wait(60);
    events.push({ type: "text_end", contentIndex: 0, content: text, partial: output });
    output.stopReason = "stop";
    events.push({ type: "done", reason: "stop", message: output });
    events.end();
  }).catch(error => {
    output.stopReason = error.message === "aborted" ? "aborted" : "error";
    output.errorMessage = error.message;
    if (!["provider offline", "aborted", "fixture provider failed", "fixture 503"].includes(error.message)) appendFileSync("errors", `${error.stack}\n`);
    events.push({ type: "error", reason: output.stopReason, error: output });
    events.end();
  });
  return events;
}

export default function (pi: ExtensionAPI) {
  let sent = false;
  generate = () => pi.sendUserMessage("Generated approval", { deliverAs: "steer" });
  pi.on("input", event => {
    if (event.source === "interactive" && event.text === "Status please") queued = true;
  });
  pi.on("turn_end", () => {
    if (process.env.SCENARIO !== "generated" || sent) return;
    sent = true;
    pi.sendUserMessage("Generated approval", { deliverAs: "followUp" });
  });
  pi.registerTool({
    name: "ask_user_question", label: "Choice", description: "Test a structured owner decision",
    parameters: Type.Object({ questions: Type.Array(Type.Any()) }),
    async execute(_id, { questions }) {
      if (!questions.length) throw new Error("questionnaire unavailable");
      const question = questions[0].question;
      const answer = process.env.SCENARIO === "choice-yes" ? "YES" : process.env.SCENARIO === "choice-no" ? "NO" : "A";
      return { content: [{ type: "text", text: "See structured answer" }], details: {
        answers: [{ questionIndex: 0, question, answer }], cancelled: process.env.SCENARIO === "choice-cancel",
      } };
    },
  });
  pi.registerProvider("review-test", {
    baseUrl: "http://review-test.invalid", apiKey: "fixture", api: "review-test-api",
    models: [{ id: "fixture", name: "Fixture", reasoning: false, input: ["text"],
      cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 }, contextWindow: 64000, maxTokens: 2048 }],
    streamSimple: stream,
  });
}
