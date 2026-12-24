// Pure helpers for the OpenCode chat panel: parsing what the OpenCode service
// returns, turning it into rows the QML views can draw, and formatting small
// pieces of text. Nothing here touches QML or the filesystem, so it can be
// exercised directly with Node (see tests/chatapi.test.js).

var STATUS_MARKER = "\n__STATUS__"

// api.sh prints the response body followed by "\n__STATUS__<code>".
// Returns { ok, status, data, error }.
function parseApiResponse(raw) {
  var text = String(raw === undefined || raw === null ? "" : raw)
  var idx = text.lastIndexOf(STATUS_MARKER)
  var body = text
  var status = 0
  if (idx >= 0) {
    body = text.slice(0, idx)
    var code = text.slice(idx + STATUS_MARKER.length).trim()
    var nl = code.indexOf("\n")
    if (nl >= 0) code = code.slice(0, nl)
    status = parseInt(code, 10) || 0
  }
  if (!status) return { ok: false, status: 0, data: null, error: "unreachable" }

  var data = null
  var trimmed = body.trim()
  if (trimmed) {
    try { data = JSON.parse(trimmed) } catch (e) { data = null }
  }
  if (status >= 200 && status < 300) return { ok: true, status: status, data: data, error: "" }

  var message = "HTTP " + status
  if (data && typeof data === "object") {
    if (typeof data.message === "string" && data.message) message = data.message
    else if (data.error && typeof data.error.message === "string") message = data.error.message
    else if (typeof data._tag === "string") message = data._tag
  }
  return { ok: false, status: status, data: data, error: message }
}

// One line of the event stream. Only "data:" lines carry JSON in OpenCode's
// stream; comments (": heartbeat"), "event:" lines and blanks are ignored.
function parseEventLine(line) {
  var text = String(line === undefined || line === null ? "" : line).trim()
  if (text.indexOf("data:") !== 0) return null
  var payload = text.slice(5).trim()
  if (!payload || payload.charAt(0) !== "{") return null
  var obj = null
  try { obj = JSON.parse(payload) } catch (e) { return null }
  return obj && typeof obj === "object" ? obj : null
}

// StructuredError from a failed step/retry event, reduced to one line.
function eventErrorText(data) {
  var err = data && data.error
  if (!err) return ""
  if (typeof err === "string") return err
  if (typeof err.message === "string" && err.message) return err.message
  if (typeof err.name === "string" && err.name) return err.name
  return ""
}

function collapse(text) {
  return String(text === undefined || text === null ? "" : text).replace(/\s+/g, " ").trim()
}

function truncate(text, max) {
  var s = String(text === undefined || text === null ? "" : text)
  if (s.length <= max) return s
  return s.slice(0, Math.max(0, max - 1)).replace(/\s+$/, "") + "\u2026"
}

function truncateStart(text, max) {
  var s = String(text === undefined || text === null ? "" : text)
  if (s.length <= max) return s
  return "\u2026" + s.slice(s.length - (max - 1))
}

function dirLabel(dir, home) {
  var d = String(dir || "")
  var h = String(home || "").replace(/\/+$/, "")
  if (!d) return ""
  if (h && d === h) return "~"
  if (h && d.indexOf(h + "/") === 0) return "~" + d.slice(h.length)
  return d
}

function shortPath(path, home) {
  var s = dirLabel(path, home)
  return truncateStart(s, 64)
}

// A one-line summary of a tool call's input, for the slim tool rows.
function toolSummary(name, input, home) {
  var args = input && typeof input === "object" ? input : {}
  if (typeof args.command === "string" && args.command) return truncate(collapse(args.command), 110)
  if (typeof args.filePath === "string" && args.filePath) return shortPath(args.filePath, home)
  if (typeof args.pattern === "string" && args.pattern) {
    var where = typeof args.path === "string" && args.path ? " in " + shortPath(args.path, home) : ""
    return truncate(collapse(args.pattern) + where, 110)
  }
  if (typeof args.path === "string" && args.path) return shortPath(args.path, home)
  if (typeof args.query === "string" && args.query) return truncate(collapse(args.query), 110)
  if (typeof args.url === "string" && args.url) return truncate(args.url, 110)
  if (typeof args.description === "string" && args.description) return truncate(collapse(args.description), 110)
  for (var key in args) {
    var value = args[key]
    if (typeof value === "string" && value) return truncate(collapse(key + ": " + value), 110)
  }
  return ""
}

function toolRowName(name) {
  var n = String(name || "tool")
  return n
}

// Turns the session messages response ({ data: [...] }, newest first) into
// display items in reading order. "idle" markers and reasoning parts are
// skipped; text and tool parts become separate items.
function parseTranscript(response, home) {
  var list = response && Array.isArray(response.data) ? response.data.slice() : []
  list.reverse()
  var items = []
  for (var i = 0; i < list.length; i++) {
    var msg = list[i]
    if (!msg || typeof msg !== "object") continue
    // msgId is the assistant message id (the stream's assistantMessageID);
    // the panel uses it to tell when a streaming step has been persisted.
    var msgId = String(msg.id || "")
    if (msg.type === "user") {
      var userText = typeof msg.text === "string" ? msg.text : ""
      if (!userText) continue
      items.push({ kind: "user", key: String(msg.id || ("u" + i)), msgId: msgId, text: userText })
    } else if (msg.type === "assistant") {
      var parts = Array.isArray(msg.content) ? msg.content : []
      for (var j = 0; j < parts.length; j++) {
        var part = parts[j]
        if (!part || typeof part !== "object") continue
        if (part.type === "text" && typeof part.text === "string" && part.text) {
          items.push({ kind: "assistant", key: msgId + ":" + j, msgId: msgId, text: part.text })
        } else if (part.type === "tool") {
          var state = part.state && typeof part.state === "object" ? part.state : {}
          var status = "done"
          if (state.status === "error" || state.status === "failed") status = "error"
          else if (state.status && state.status !== "completed") status = "running"
          items.push({
            kind: "tool",
            key: msgId + ":tool:" + String(part.id || j),
            msgId: msgId,
            name: toolRowName(part.name),
            summary: toolSummary(part.name, state.input, home),
            status: status
          })
        }
      }
    }
  }
  return items
}

function relativeTime(ms, nowMs) {
  var t = Number(ms) || 0
  if (!t) return ""
  var diff = Math.max(0, (Number(nowMs) || Date.now()) - t)
  var minutes = Math.floor(diff / 60000)
  if (minutes < 1) return "now"
  if (minutes < 60) return minutes + "m"
  var hours = Math.floor(minutes / 60)
  if (hours < 24) return hours + "h"
  var days = Math.floor(hours / 24)
  if (days < 7) return days + "d"
  var weeks = Math.floor(days / 7)
  if (weeks < 5) return weeks + "w"
  var months = Math.floor(days / 30)
  if (months < 12) return months + "mo"
  return Math.floor(days / 365) + "y"
}

function providerLabel(providerID) {
  var id = String(providerID || "")
  var known = {
    "deepseek": "DeepSeek",
    "opencode": "OpenCode",
    "openai": "OpenAI",
    "anthropic": "Anthropic",
    "google": "Google",
    "xai": "xAI",
    "groq": "Groq",
    "mistral": "Mistral",
    "openrouter": "OpenRouter",
    "github-copilot": "GitHub Copilot",
    "amazon-bedrock": "Amazon Bedrock",
    "google-vertex": "Google Vertex",
    "azure": "Azure",
    "local": "Local"
  }
  if (known[id.toLowerCase()]) return known[id.toLowerCase()]
  if (!id) return ""
  return id.split(/[-_]/).map(function(word) {
    return word ? word.charAt(0).toUpperCase() + word.slice(1) : ""
  }).join(" ")
}

function modelKey(ref) {
  if (!ref || typeof ref !== "object") return ""
  return String(ref.providerID || "") + "/" + String(ref.id || ref.modelID || "")
}

function modelDisplay(ref, models) {
  if (!ref || typeof ref !== "object") return ""
  var id = String(ref.id || ref.modelID || "")
  var providerID = String(ref.providerID || "")
  var list = Array.isArray(models) ? models : []
  for (var i = 0; i < list.length; i++) {
    var m = list[i]
    if (!m) continue
    var mid = String(m.modelID || m.id || "")
    if (mid === id && (!providerID || m.providerID === providerID)) return String(m.name || mid)
  }
  return id
}

// Groups sessions by their location directory. Directories appear in order of
// their newest session; inside each directory the newest session is first.
// query matches the title or the directory. Returns rows for a ListView:
// { kind: "header", ... } and { kind: "session", selectable: true, ... }.
function buildSessionRows(sessions, query, home, nowMs, currentId) {
  var list = Array.isArray(sessions) ? sessions.slice() : []
  var q = String(query || "").trim().toLowerCase()
  list.sort(function(a, b) {
    var ta = Number(a && a.time && a.time.updated) || 0
    var tb = Number(b && b.time && b.time.updated) || 0
    return tb - ta
  })

  var groups = {}
  var order = []
  for (var i = 0; i < list.length; i++) {
    var s = list[i]
    if (!s || !s.id) continue
    var dir = String(s.location && s.location.directory || "")
    var title = String(s.title || "")
    if (q && title.toLowerCase().indexOf(q) < 0 && dir.toLowerCase().indexOf(q) < 0) continue
    if (!groups[dir]) {
      groups[dir] = []
      order.push(dir)
    }
    groups[dir].push(s)
  }

  var rows = []
  for (var g = 0; g < order.length; g++) {
    var groupDir = order[g]
    rows.push({ kind: "header", key: "h:" + groupDir, label: dirLabel(groupDir, home) || "Other" })
    var members = groups[groupDir]
    for (var k = 0; k < members.length; k++) {
      var m = members[k]
      var updated = Number(m.time && m.time.updated) || 0
      rows.push({
        kind: "session",
        selectable: true,
        key: "s:" + m.id,
        id: m.id,
        title: String(m.title || "Untitled"),
        model: String(m.model && m.model.id || ""),
        modelProvider: String(m.model && m.model.providerID || ""),
        time: relativeTime(updated, nowMs),
        current: m.id === currentId
      })
    }
  }
  return rows
}

// Chat models the service offers, filtered by a search query. The current
// model is listed first, the rest keep the service's order.
function buildModelRows(models, query, currentRef) {
  var list = Array.isArray(models) ? models : []
  var q = String(query || "").trim().toLowerCase()
  var currentKey = modelKey(currentRef)
  var first = []
  var rest = []
  for (var i = 0; i < list.length; i++) {
    var m = list[i]
    if (!m || typeof m !== "object") continue
    if (m.type && m.type !== "chat") continue
    if (m.enabled === false) continue
    var id = String(m.modelID || m.id || "")
    if (!id) continue
    var providerID = String(m.providerID || "")
    var name = String(m.name || id)
    var provider = providerLabel(providerID)
    var haystack = (name + " " + provider + " " + providerID + " " + id).toLowerCase()
    if (q && haystack.indexOf(q) < 0) continue
    var key = providerID + "/" + id
    var isCurrent = !!currentKey && key === currentKey
    var row = {
      kind: "model",
      selectable: true,
      key: key,
      id: id,
      modelID: id,
      providerID: providerID,
      name: name,
      provider: provider,
      current: isCurrent
    }
    if (isCurrent) first.push(row)
    else rest.push(row)
  }
  return first.concat(rest)
}

// Recent project directories from the sessions, newest first, plus ~/Work
// when no recent session used it. A row per directory for the new-chat picker.
function buildProjectRows(sessions, home, defaultDir) {
  var list = Array.isArray(sessions) ? sessions : []
  var h = String(home || "").replace(/\/+$/, "")
  var fallback = String(defaultDir || (h ? h + "/Work" : ""))
  var byDir = {}
  var order = []
  for (var i = 0; i < list.length; i++) {
    var s = list[i]
    if (!s) continue
    var dir = String(s.location && s.location.directory || "")
    if (!dir) continue
    var updated = Number(s.time && s.time.updated) || 0
    if (!byDir[dir]) {
      byDir[dir] = { dir: dir, updated: updated, count: 0 }
      order.push(dir)
    }
    byDir[dir].count += 1
    if (updated > byDir[dir].updated) byDir[dir].updated = updated
  }
  var dirs = order.map(function(d) { return byDir[d] })
  dirs.sort(function(a, b) { return b.updated - a.updated })
  if (fallback && !byDir[fallback]) dirs.unshift({ dir: fallback, updated: 0, count: 0 })
  var rows = []
  for (var k = 0; k < dirs.length; k++) {
    var d = dirs[k]
    rows.push({
      kind: "project",
      selectable: true,
      key: "p:" + d.dir,
      dir: d.dir,
      label: dirLabel(d.dir, h),
      count: d.count
    })
  }
  return rows
}

// superwhisper read: the most recent dictation as { text, raw, createdAt,
// warning, delivery, ... }; older builds may return a plain string or nothing.
// delivery is "pasted" (or "typed") when Superwhisper already inserted the
// text into the focused field, "none" when it did not.
function extractDictation(readData) {
  if (readData === null || readData === undefined) return { text: "", createdAt: 0, warning: "", delivery: "" }
  if (typeof readData === "string") return { text: readData, createdAt: 0, warning: "", delivery: "" }
  if (typeof readData !== "object") return { text: "", createdAt: 0, warning: "", delivery: "" }
  var text = ""
  if (typeof readData.text === "string" && readData.text) text = readData.text
  else if (typeof readData.raw === "string" && readData.raw) text = readData.raw
  return {
    text: text,
    createdAt: Number(readData.createdAt) || 0,
    warning: typeof readData.warning === "string" ? readData.warning : "",
    delivery: typeof readData.delivery === "string" ? readData.delivery : ""
  }
}

// Appends dictated text to whatever is already in the input box, with one
// space between when needed.
function appendDictation(existing, dictated) {
  var a = String(existing || "")
  var b = String(dictated || "").trim()
  if (!b) return a
  if (!a) return b
  if (/\s$/.test(a)) return a + b
  return a + " " + b
}

if (typeof module !== "undefined" && module.exports) {
  module.exports = {
    parseApiResponse: parseApiResponse,
    parseEventLine: parseEventLine,
    eventErrorText: eventErrorText,
    toolSummary: toolSummary,
    parseTranscript: parseTranscript,
    relativeTime: relativeTime,
    providerLabel: providerLabel,
    modelKey: modelKey,
    modelDisplay: modelDisplay,
    buildSessionRows: buildSessionRows,
    buildModelRows: buildModelRows,
    buildProjectRows: buildProjectRows,
    extractDictation: extractDictation,
    appendDictation: appendDictation,
    dirLabel: dirLabel,
    shortPath: shortPath,
    truncate: truncate
  }
}
