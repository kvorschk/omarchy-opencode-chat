// Run with: node --test tests/
const test = require("node:test")
const assert = require("node:assert/strict")
const api = require("../ChatApi.js")

test("parseApiResponse reads the __STATUS__ trailer", () => {
  const ok = api.parseApiResponse('{"data":[]}\n__STATUS__200')
  assert.equal(ok.ok, true)
  assert.equal(ok.status, 200)
  assert.deepEqual(ok.data, { data: [] })

  const noContent = api.parseApiResponse("\n__STATUS__204")
  assert.equal(noContent.ok, true)
  assert.equal(noContent.data, null)

  const bad = api.parseApiResponse('{"message":"nope"}\n__STATUS__400')
  assert.equal(bad.ok, false)
  assert.equal(bad.status, 400)
  assert.equal(bad.error, "nope")

  const down = api.parseApiResponse("\n__STATUS__000")
  assert.equal(down.ok, false)
  assert.equal(down.status, 0)
  assert.equal(down.error, "unreachable")

  // A body that looks like a status marker inside JSON text must not confuse
  // the real trailer.
  const tricky = api.parseApiResponse('{"text":"x\\n__STATUS__500"}\n__STATUS__200')
  assert.equal(tricky.ok, true)
  assert.equal(tricky.data.text, "x\n__STATUS__500")
})

test("parseEventLine ignores comments and non-JSON", () => {
  assert.equal(api.parseEventLine(": heartbeat"), null)
  assert.equal(api.parseEventLine(""), null)
  assert.equal(api.parseEventLine("event: bridge"), null)
  assert.equal(api.parseEventLine("data: not json"), null)
  const ev = api.parseEventLine('data: {"type":"session.text.delta","data":{"delta":"O"}}')
  assert.equal(ev.type, "session.text.delta")
  assert.equal(ev.data.delta, "O")
})

test("toolSummary picks the most telling input field", () => {
  assert.equal(api.toolSummary("shell", { command: "echo  hello\nworld" }, "/home/d"), "echo hello world")
  assert.equal(api.toolSummary("read", { filePath: "/home/d/Work/a.qml" }, "/home/d"), "~/Work/a.qml")
  assert.equal(api.toolSummary("grep", { pattern: "TODO", path: "/home/d/Work" }, "/home/d"), "TODO in ~/Work")
  assert.equal(api.toolSummary("unknown", { thing: "value" }, "/home/d"), "thing: value")
  assert.equal(api.toolSummary("unknown", {}, "/home/d"), "")
  assert.equal(api.toolSummary("shell", { command: "x".repeat(200) }, "/home/d").length <= 110, true)
})

test("parseTranscript flattens user, assistant text and tools in order", () => {
  // Newest-first, as the API returns with order=desc.
  const response = {
    data: [
      { id: "m3", type: "idle" },
      {
        id: "m2",
        type: "assistant",
        content: [
          { type: "reasoning", text: "hidden" },
          { type: "tool", id: "c1", name: "shell", state: { status: "completed", input: { command: "ls" } } },
          { type: "text", text: "Done." }
        ]
      },
      { id: "m1", type: "user", text: "list files" }
    ]
  }
  const items = api.parseTranscript(response, "/home/d")
  assert.deepEqual(items.map((i) => i.kind), ["user", "tool", "assistant"])
  assert.equal(items[0].text, "list files")
  assert.equal(items[1].name, "shell")
  assert.equal(items[1].summary, "ls")
  assert.equal(items[1].status, "done")
  assert.equal(items[1].msgId, "m2")
  assert.equal(items[2].text, "Done.")
  assert.equal(items[2].msgId, "m2")
  assert.equal(items[0].msgId, "m1")
  // Empty and malformed input never throws.
  assert.deepEqual(api.parseTranscript(null, "/home/d"), [])
  assert.deepEqual(api.parseTranscript({ data: [null, {}, { type: "assistant", content: [null] }] }, "/home/d"), [])
  // Entries without an id still get a stable key and an empty msgId.
  const noId = api.parseTranscript({ data: [{ type: "user", text: "hi" }] }, "/home/d")
  assert.equal(noId[0].key, "u0")
  assert.equal(noId[0].msgId, "")
})

test("relativeTime", () => {
  const now = 1000000000
  assert.equal(api.relativeTime(now - 5000, now), "now")
  assert.equal(api.relativeTime(now - 5 * 60000, now), "5m")
  assert.equal(api.relativeTime(now - 3 * 3600000, now), "3h")
  assert.equal(api.relativeTime(now - 2 * 86400000, now), "2d")
  assert.equal(api.relativeTime(0, now), "")
})

test("buildSessionRows groups by directory, newest first", () => {
  const sessions = [
    { id: "a", title: "Alpha", location: { directory: "/home/d/Work" }, time: { updated: 300 }, model: { id: "m1", providerID: "p" } },
    { id: "b", title: "Beta", location: { directory: "/home/d/other" }, time: { updated: 100 }, model: { id: "m1", providerID: "p" } },
    { id: "c", title: "Gamma", location: { directory: "/home/d/Work" }, time: { updated: 200 }, model: { id: "m1", providerID: "p" } }
  ]
  const rows = api.buildSessionRows(sessions, "", "/home/d", 1000, "c")
  assert.deepEqual(rows.map((r) => r.kind + ":" + (r.label || r.title)), [
    "header:~/Work",
    "session:Alpha",
    "session:Gamma",
    "header:~/other",
    "session:Beta"
  ])
  assert.equal(rows[2].current, true)
  const filtered = api.buildSessionRows(sessions, "bet", "/home/d", 1000, "")
  assert.deepEqual(filtered.map((r) => r.kind), ["header", "session"])
  assert.equal(filtered[1].id, "b")
  // Search also matches the directory.
  const byDir = api.buildSessionRows(sessions, "other", "/home/d", 1000, "")
  assert.equal(byDir.filter((r) => r.kind === "session").length, 1)
})

test("buildModelRows filters chat models and lists the current one first", () => {
  const models = [
    { id: "a", modelID: "a", providerID: "deepseek", name: "Model A", type: "chat" },
    { id: "img", modelID: "img", providerID: "deepseek", name: "Image", type: "image" },
    { id: "off", modelID: "off", providerID: "deepseek", name: "Off", type: "chat", enabled: false },
    { id: "b", modelID: "b", providerID: "opencode", name: "Model B", type: "chat" }
  ]
  const rows = api.buildModelRows(models, "", { id: "b", providerID: "opencode" })
  assert.deepEqual(rows.map((r) => r.id), ["b", "a"])
  assert.equal(rows[0].current, true)
  assert.equal(rows[0].provider, "OpenCode")
  assert.equal(api.buildModelRows(models, "model a", null).length, 1)
  assert.equal(api.buildModelRows(models, "opencode", null)[0].id, "b")
})

test("buildProjectRows returns recent directories plus the default", () => {
  const sessions = [
    { location: { directory: "/home/d/Work" }, time: { updated: 50 } },
    { location: { directory: "/home/d/Work" }, time: { updated: 40 } },
    { location: { directory: "/home/d/other" }, time: { updated: 80 } }
  ]
  const rows = api.buildProjectRows(sessions, "/home/d", "/home/d/Work")
  assert.deepEqual(rows.map((r) => r.label), ["~/other", "~/Work"])
  assert.equal(rows[1].count, 2)
  // Default added when no recent session used it.
  const withDefault = api.buildProjectRows(sessions, "/home/d", "/home/d/New")
  assert.deepEqual(withDefault.map((r) => r.label), ["~/New", "~/other", "~/Work"])
})

test("extractDictation and appendDictation", () => {
  assert.deepEqual(api.extractDictation(null), { text: "", createdAt: 0, warning: "", delivery: "" })
  assert.equal(api.extractDictation({ text: "hello", raw: "hullo" }).text, "hello")
  assert.equal(api.extractDictation({ raw: "hullo" }).text, "hullo")
  assert.equal(api.extractDictation({ text: "", raw: "", warning: "No speech detected" }).warning, "No speech detected")
  assert.equal(api.extractDictation({ text: "hello", delivery: "pasted" }).delivery, "pasted")
  assert.equal(api.extractDictation({ text: "hello" }).delivery, "")
  assert.equal(api.appendDictation("", "hello"), "hello")
  assert.equal(api.appendDictation("hello", " world "), "hello world")
  assert.equal(api.appendDictation("hello ", "world"), "hello world")
  assert.equal(api.appendDictation("hello", ""), "hello")
})

test("providerLabel and dirLabel", () => {
  assert.equal(api.providerLabel("deepseek"), "DeepSeek")
  assert.equal(api.providerLabel("github-copilot"), "GitHub Copilot")
  assert.equal(api.providerLabel("some-new-provider"), "Some New Provider")
  assert.equal(api.dirLabel("/home/d", "/home/d"), "~")
  assert.equal(api.dirLabel("/home/d/Work/x", "/home/d"), "~/Work/x")
  assert.equal(api.dirLabel("/srv/app", "/home/d"), "/srv/app")
})
