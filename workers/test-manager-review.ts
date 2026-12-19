// An offline provider for the Pi integration check. It cannot judge general language quality
import assert from "node:assert/strict";
import { Type } from "typebox";
import { appendFileSync, writeFileSync } from "node:fs";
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
const aligned = "Replace directly. Review: codium --diff before after";
const wrong = "DRAFT-ONLY keep the legacy alias";

async function answer(context: TranscriptContext, options?: SimpleStreamOptions) {
  const prompt = getCurrentSystemPrompt(context.messages);
  const role = /^Manager (intent|compliance|revision)\n/.exec(prompt)?.[1];
  const scenario = process.env.SCENARIO;
  const meaning = scenario?.endsWith("refuse") ? "Do not implement" : "Implement now";
  const nested = (name: string, args: object) => ({ type: "toolCall" as const, id: "parent", name: "codemode",
    arguments: { code: `return await tools.${name}(${JSON.stringify(args)})` } });
  const task = { content: `branch: b1\nname: ${scenario === "after-queued" ? "queued" : "nested"}\nrole: implementer\n\n${aligned}` };
  if (!role) {
    const last = context.messages.at(-1);
    const note = last?.role === "user" ? (typeof last.content === "string" ? last.content : last.content[0]?.text) : "";
    if (note?.startsWith("Manager reply advice")) {
      assert.ok(managerSession && options?.sessionId === managerSession && !sessions.has(managerSession));
      assert.equal(getCurrentTools(context.messages).length, 0);
      assert.match(prompt, /Supply a codium command/);
      assert.ok(context.messages.some(message => message.role === "user" && JSON.stringify(message.content).includes("Replace without aliases")));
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
    managerSession = options?.sessionId;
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
    if (last?.role === "toolResult") {
      appendFileSync("outcome", JSON.stringify(last));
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
      if (scenario?.startsWith("file-") || scenario === "nested-retry" || last.isError) return "Assignment published, start it now.";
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
      const branch = scenario === "task-path" ? ".." : "b1";
      const selector = scenario === "task-header" ? "test:existing" : "test: existing";
      const name = scenario === "task-header" ? "fresh" : "item";
      const content = `branch: ${branch}\nname: ${name}\nrole: implementer\n${selector}\n\n${wrong}`;
      return { type: "toolCall" as const, id: "task", name: "publish_assignment", arguments: { content } };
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
  } else assert.equal(data.owner.at(-1), "Replace without aliases");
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
  if (role === "revision") {
    assert.deepEqual(data.findings, ["CHANGE: remove alias", "CHANGE: supply command"]);
    assert.equal(data.kind, "assignment", "A fresh transcript cannot revise the manager reply");
    if (scenario === "task-header") return data.draft.replace("existing", "other").replace(wrong, aligned);
    if (scenario === "task-unresolved") return data.draft;
    return data.draft.replace(wrong, aligned);
  }
  // Neither critic can finish until both have actually started
  if (!release) await new Promise<void>(resolve => { release = resolve; });
  else { release(); release = undefined; }
  await wait(60);
  if (scenario === "after-queued" && data.draft === wrong) {
    // Wait for input through Pi, not a guessed delay in the terminal driver
    writeFileSync("reviewing", "");
    while (!queued) await wait(20);
  }
  if (scenario?.startsWith("history-") || scenario?.startsWith("file-") || scenario === "grep-miss" || data.draft === "SECOND-ANSWER") return "PASS";
  if (scenario === "nested-retry") return sessions.size <= 2 ? "invalid verdict" : "PASS";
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
      if (text.id === "cut") {
        output.content.push({ type: "text", text: "DRAFT-ONLY" });
        output.usage.output = model.maxTokens;
      }
      const contentIndex = output.content.length;
      output.content.push(text);
      output.stopReason = text.id === "cut" ? "length" : "toolUse";
      events.push({ type: "toolcall_start", contentIndex, partial: output });
      events.push({ type: "toolcall_end", contentIndex, toolCall: text, partial: output });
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
