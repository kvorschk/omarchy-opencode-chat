import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Wayland
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "ChatApi.js" as Api

// OpenCode Chat — a top-right overlay that talks to the running OpenCode
// background service over its local HTTP API. Sessions are the same ones the
// TUI and every other client use. Replies stream in from /api/event while the
// panel is open; with keepLoaded the event stream and any reply keep going
// while the panel is hidden, and Esc only hides it.

Item {
  id: root

  property string omarchyPath: Quickshell.env("OMARCHY_PATH")
  property var shell: null
  property var manifest: null

  readonly property string pluginId: (root.manifest && root.manifest.id) || "dorian.opencode-chat"
  readonly property string sourceDir: {
    var fromManifest = root.manifest && root.manifest.__sourceDir
    if (fromManifest) return String(fromManifest).replace(/\/+$/, "")
    return decodeURIComponent(String(Qt.resolvedUrl(".")).replace(/^file:\/\//, "").replace(/\/+$/, ""))
  }
  readonly property string home: Quickshell.env("HOME") || ""
  readonly property string defaultProjectDir: root.home ? root.home + "/Work" : ""

  // Surfaces share the [menu] theme tokens, like the emoji picker and the
  // clipboard manager, so themes that style the menu style this panel too.
  property color background: Commons.Color.menu.background
  property color foreground: Commons.Color.menu.text
  property color border: Commons.Color.menu.border
  property var borderSpec: Border.surfaceSpec("menu", "border", border, Math.max(1, Style.space(2)))
  property color scrim: Commons.Color.menu.scrim
  property color selectedBackground: Commons.Color.menu.selectedBackground
  property color selectedText: Commons.Color.menu.selectedText
  readonly property color mutedForeground: Util.alpha(foreground, 0.6)
  readonly property color faintForeground: Util.alpha(foreground, 0.38)
  readonly property color fieldFill: Util.alpha(foreground, 0.055)
  readonly property color fieldBorder: Util.alpha(foreground, 0.14)
  readonly property int cornerRadius: Style.cornerRadius
  property string fontFamily: Style.font.menuFamily

  // Layout: top-right under the bar, close to the edge without touching it.
  readonly property int topGap: Style.bar.sizeHorizontal + Style.space(12)
  readonly property int rightGap: Style.space(14)
  readonly property int bottomGap: Style.space(14)
  readonly property int cardPadding: Style.space(14)

  Translations {
    id: strings
    directory: Qt.resolvedUrl("i18n")
  }

  // ------------------------------------------------------------- state

  property bool opened: false
  property string view: "chat"          // chat | sessions | models | projects
  property bool serviceOk: true
  property bool serviceChecked: false
  property bool eventsConnected: false
  property var sessions: []
  property string currentSessionId: ""
  property var currentSession: null
  property var preferredModel: null     // { id, providerID } picked for new chats
  property var defaultModel: null       // the service's default model, ref form
  property var models: []
  property bool modelsLoaded: false
  property var messages: []             // persisted transcript items
  // In-flight step, rendered separately below the persisted list so tokens
  // arriving do not rebuild the transcript's delegates. liveText is the only
  // value that changes per token.
  property string liveStepId: ""
  property string liveText: ""
  property bool liveThinking: false
  property var liveTools: []            // { id, name, summary, status }
  property bool busy: false
  property bool scrollScheduled: false
  property var permissions: []
  property string inputText: ""
  property bool followTail: true
  property string notice: ""
  property string lastError: ""

  // List sub-views
  property string listQuery: ""
  property var listRows: []
  property int listIndex: -1

  // Dictation through Superwhisper
  property bool whisperReady: false
  property string whisperPhase: "idle"
  property bool dictating: false
  // -1 until a status has been seen; then the createdAt of the newest
  // dictation already dealt with. Older dictations are never inserted.
  property double whisperBaselineAt: -1
  property double whisperReadTargetAt: 0
  property double whisperReadQueuedAt: 0
  // Bumped whenever a start/stop command is issued, so a status poll that
  // was already in flight cannot overwrite the optimistic phase.
  property int whisperGeneration: 0
  property bool whisperCancelled: false

  readonly property bool recording: root.whisperPhase === "recording"
  readonly property bool dictationActive: root.whisperPhase === "starting"
    || root.whisperPhase === "recording" || root.whisperPhase === "stopping"
    || root.whisperPhase === "transcribing" || root.whisperPhase === "processing"

  // "Working…" shows while a turn is active and nothing live is on screen yet.
  readonly property bool workingVisible: root.busy && root.liveText === ""
    && !root.liveThinking && root.liveTools.length === 0
  readonly property bool liveVisible: root.liveText !== "" || root.liveThinking
    || root.liveTools.length > 0 || root.workingVisible

  // The single line of the in-flight step: its text, or a muted placeholder.
  readonly property string liveLine: root.liveText !== ""
    ? root.liveText
    : (root.liveThinking ? strings.t("state.thinking")
      : (root.workingVisible ? strings.t("state.working") : ""))
  readonly property bool liveLineMuted: root.liveText === ""

  readonly property bool transcriptEmpty: root.messages.length === 0 && !root.liveVisible

  function modelRef() {
    if (root.currentSession && root.currentSession.model) return root.currentSession.model
    if (root.preferredModel) return root.preferredModel
    return root.defaultModel
  }

  readonly property string currentModelName: {
    var ref = root.modelRef()
    if (!ref) return ""
    return Api.modelDisplay(ref, root.models) || String(ref.id || "")
  }

  readonly property string headerTitle: {
    if (root.view === "sessions") return strings.t("sessions.title")
    if (root.view === "models") return strings.t("models.title")
    if (root.view === "projects") return strings.t("projects.title")
    if (root.currentSession && root.currentSession.title) return String(root.currentSession.title)
    if (root.currentSession && root.currentSession.id) return strings.t("title")
    return strings.t("title")
  }

  readonly property string headerSubtitle: {
    var dir = root.currentSession && root.currentSession.location ? String(root.currentSession.location.directory || "") : ""
    return dir ? Api.dirLabel(dir, root.home) : ""
  }

  readonly property string inputPlaceholder: {
    if (root.whisperPhase === "recording") return strings.t("input.listening")
    if (root.dictating) return strings.t("input.transcribing")
    return strings.t("input.placeholder")
  }

  // ------------------------------------------------------- open / close

  function open(payloadJson) {
    root.opened = true
    root.view = "chat"
    root.listQuery = ""
    root.listIndex = -1
    root.notice = ""
    root.followTail = true
    // Baseline against dictations from before this open, unless one is in
    // flight: that one is finished into the input box even if the panel is
    // closed again before it completes.
    if (!root.dictating) root.whisperBaselineAt = -1
    root.ensureService()
    root.runWhisperStatus()
    root.focusActiveView()
  }

  function close() {
    root.opened = false
    root.view = "chat"
    root.listQuery = ""
    root.listRows = []
    root.listIndex = -1
  }

  function dismiss() {
    if (root.shell && typeof root.shell.hide === "function") root.shell.hide(root.pluginId)
    else root.close()
  }

  function focusActiveView() {
    Qt.callLater(function() {
      if (!root.opened) return
      if (root.view === "chat") {
        if (root.serviceOk && chatInput.visible) chatInput.forceActiveFocus()
      } else if (listFilter.visible) {
        listFilter.forceActiveFocus()
      }
    })
  }

  function focusInput() {
    Qt.callLater(function() {
      if (root.opened && root.view === "chat" && chatInput.visible) chatInput.forceActiveFocus()
    })
  }

  function showNotice(text) {
    root.notice = String(text || "")
    if (root.notice) noticeTimer.restart()
  }

  function handleEscape() {
    if (root.view !== "chat") {
      root.view = "chat"
      root.listQuery = ""
      root.listIndex = -1
      root.focusActiveView()
    } else {
      root.dismiss()
    }
  }

  // --------------------------------------------------------- API queue

  property var apiQueue: []
  property var apiActive: null

  function apiCall(method, path, body, callback) {
    root.apiQueue.push({
      method: String(method || "GET"),
      path: String(path || "/api/info"),
      body: body === undefined || body === null ? null : String(body),
      cb: callback
    })
    root.pumpApi()
  }

  function pumpApi() {
    if (apiProc.running || root.apiActive !== null || root.apiQueue.length === 0) return
    var item = root.apiQueue.shift()
    var needsBody = item.method === "POST" || item.method === "PUT" || item.method === "PATCH"
    root.apiActive = item
    apiProc.payload = needsBody ? (item.body === null ? "{}" : item.body) : ""
    apiProc.stdinEnabled = needsBody
    apiProc.command = ["bash", root.sourceDir + "/scripts/api.sh", item.method, item.path]
    apiProc.running = true
  }

  // --------------------------------------------------- sessions & chats

  function ensureService() {
    root.apiCall("GET", "/api/session?limit=80&order=desc", null, function(res) {
      root.serviceChecked = true
      if (!res.ok) {
        root.serviceOk = false
        root.lastError = res.error
        return
      }
      root.serviceOk = true
      root.lastError = ""
      root.sessions = res.data && Array.isArray(res.data.data) ? res.data.data : []
      root.syncCurrentSession(true)
      if (root.currentSessionId) {
        root.reloadMessages()
        root.loadPermissions()
      }
      // Resolve the model chip's name without waiting for the model picker.
      if (!root.modelsLoaded) root.loadModels(null)
    })
  }

  function refreshSessions() {
    root.apiCall("GET", "/api/session?limit=80&order=desc", null, function(res) {
      if (!res.ok) {
        if (res.status === 0) root.serviceOk = false
        return
      }
      root.serviceOk = true
      root.sessions = res.data && Array.isArray(res.data.data) ? res.data.data : []
      root.syncCurrentSession(false)
      if (root.view !== "chat") root.rebuildList(false)
    })
  }

  function scheduleSessionsRefresh() {
    sessionsRefreshTimer.restart()
  }

  function syncCurrentSession(fallbackToFirst) {
    var found = null
    for (var i = 0; i < root.sessions.length; i++) {
      if (root.sessions[i] && root.sessions[i].id === root.currentSessionId) {
        found = root.sessions[i]
        break
      }
    }
    if (found) {
      root.currentSession = found
      return
    }
    if (fallbackToFirst) {
      if (root.sessions.length > 0) {
        root.selectSession(root.sessions[0].id, false)
      } else {
        root.currentSessionId = ""
        root.currentSession = null
        root.messages = []
        root.clearLive()
        root.permissions = []
        root.busy = false
      }
    }
  }

  function selectSession(id, focusAfter) {
    if (!id) return
    root.currentSessionId = id
    root.currentSession = null
    root.syncCurrentSession(false)
    root.messages = []
    root.clearLive()
    root.permissions = []
    root.busy = false
    root.followTail = true
    root.view = "chat"
    root.listQuery = ""
    root.listIndex = -1
    root.reloadMessages()
    root.loadPermissions()
    if (focusAfter) root.focusInput()
  }

  function patchSession(id, patch) {
    var next = []
    for (var i = 0; i < root.sessions.length; i++) {
      var s = root.sessions[i]
      if (s && s.id === id) {
        var copy = {}
        for (var k in s) copy[k] = s[k]
        for (var p in patch) copy[p] = patch[p]
        s = copy
      }
      next.push(s)
    }
    root.sessions = next
    if (id === root.currentSessionId) {
      for (var j = 0; j < next.length; j++) {
        if (next[j] && next[j].id === id) { root.currentSession = next[j]; break }
      }
    }
  }

  function setCurrentModelRef(ref) {
    if (!ref || typeof ref !== "object") return
    root.patchSession(root.currentSessionId, { model: ref })
  }

  // Fetches the persisted transcript. `retire` names a streaming step that the
  // reload is expected to take over: { step: "<assistantMessageID>", force }.
  // The live footer stays on screen until the response arrives, then the
  // persisted list replaces it in the same turn, so nothing blinks out in
  // between. A step is only retired once the reload actually contains it
  // (unless force is set), and never after the user has moved on to another
  // step or session.
  function reloadMessages(retire) {
    var retireStep = retire && retire.step ? String(retire.step) : ""
    var force = !!(retire && retire.force)
    var sid = root.currentSessionId
    if (!sid) {
      root.messages = []
      return
    }
    root.apiCall("GET", "/api/session/" + encodeURIComponent(sid) + "/message?order=desc&limit=60", null, function(res) {
      if (sid !== root.currentSessionId) return
      if (!res.ok) return
      var items = Api.parseTranscript(res.data, root.home)
      // Skipping an unchanged replacement keeps the ListView from rebuilding
      // its delegates for nothing.
      if (JSON.stringify(items) !== JSON.stringify(root.messages)) root.messages = items
      if (retireStep && root.liveStepId === retireStep) {
        var persisted = force
        if (!persisted) {
          for (var i = 0; i < items.length; i++) {
            if (items[i].msgId === retireStep) { persisted = true; break }
          }
        }
        if (persisted) root.clearLive()
      }
      root.scheduleScroll()
    })
  }

  function sendPrompt() {
    var text = String(root.inputText || "").trim()
    if (!text) return
    if (!root.serviceOk) {
      root.showNotice(strings.t("notice.offline"))
      return
    }
    if (!root.currentSessionId) {
      root.openView("projects")
      return
    }
    var sid = root.currentSessionId
    root.inputText = ""
    root.notice = ""
    root.apiCall("POST", "/api/session/" + encodeURIComponent(sid) + "/prompt", JSON.stringify({ text: text }), function(res) {
      if (sid !== root.currentSessionId) return
      if (!res.ok) {
        if (res.status === 0) root.serviceOk = false
        if (root.inputText === "") root.inputText = text
        root.showNotice(strings.t("notice.sendFailed").arg(res.error))
        return
      }
      root.busy = true
      root.reloadMessages()
      root.scheduleScroll()
    })
    root.focusInput()
  }

  function createSession(dir) {
    if (!dir) return
    var body = { location: { directory: String(dir) } }
    if (root.preferredModel) body.model = root.preferredModel
    root.apiCall("POST", "/api/session", JSON.stringify(body), function(res) {
      if (!res.ok) {
        root.view = "chat"
        root.showNotice(strings.t("notice.newChatFailed").arg(res.error))
        root.focusActiveView()
        return
      }
      var s = res.data && res.data.data ? res.data.data : null
      if (!s || !s.id) {
        root.view = "chat"
        root.showNotice(strings.t("notice.newChatFailed").arg("invalid response"))
        root.focusActiveView()
        return
      }
      var next = [s]
      for (var i = 0; i < root.sessions.length; i++) {
        if (root.sessions[i] && root.sessions[i].id !== s.id) next.push(root.sessions[i])
      }
      root.sessions = next
      root.selectSession(s.id, true)
    })
  }

  // --------------------------------------------------------- permissions

  function loadPermissions() {
    var sid = root.currentSessionId
    if (!sid) {
      root.permissions = []
      return
    }
    root.apiCall("GET", "/api/session/" + encodeURIComponent(sid) + "/permission", null, function(res) {
      if (sid !== root.currentSessionId || !res.ok) return
      var list = res.data && Array.isArray(res.data.data) ? res.data.data : []
      var out = []
      for (var i = 0; i < list.length; i++) {
        var p = list[i]
        if (!p || !p.id) continue
        out.push({
          id: String(p.id),
          sessionID: String(p.sessionID || sid),
          action: String(p.action || "permission"),
          resources: Array.isArray(p.resources) ? p.resources.map(function(r) { return String(r) }) : [],
          message: String(p.message || "")
        })
      }
      // Keep any request that arrived over the event stream while this call
      // was in flight.
      var known = {}
      for (var k = 0; k < out.length; k++) known[out[k].id] = true
      for (var m = 0; m < root.permissions.length; m++) {
        var live = root.permissions[m]
        if (live && live.sessionID === sid && !known[live.id]) out.push(live)
      }
      root.permissions = out
    })
  }

  function addPermission(data) {
    if (!data || !data.id) return
    var id = String(data.id)
    for (var i = 0; i < root.permissions.length; i++) {
      if (root.permissions[i] && root.permissions[i].id === id) return
    }
    var next = root.permissions.slice()
    next.push({
      id: id,
      sessionID: String(data.sessionID || root.currentSessionId),
      action: String(data.action || "permission"),
      resources: Array.isArray(data.resources) ? data.resources.map(function(r) { return String(r) }) : [],
      message: String(data.message || "")
    })
    root.permissions = next
    root.scheduleScroll()
  }

  function removePermission(requestID) {
    var next = []
    for (var i = 0; i < root.permissions.length; i++) {
      if (root.permissions[i] && root.permissions[i].id !== String(requestID)) next.push(root.permissions[i])
    }
    root.permissions = next
  }

  function replyPermission(request, decision) {
    if (!request || !request.id) return
    var sid = request.sessionID || root.currentSessionId
    var rid = request.id
    root.removePermission(rid)
    root.apiCall("POST", "/api/session/" + encodeURIComponent(sid) + "/permission/" + encodeURIComponent(rid) + "/reply",
      JSON.stringify({ decision: decision }), function(res) {
        if (!res.ok) root.showNotice(strings.t("notice.sendFailed").arg(res.error))
        // A refused or failed reply is re-announced by the next permission.asked,
        // or comes back with the next permission list refresh.
        if (sid === root.currentSessionId) root.loadPermissions()
      })
  }

  function permissionDetail(permission) {
    if (!permission) return ""
    var parts = []
    var resources = permission.resources || []
    for (var i = 0; i < resources.length && i < 3; i++) parts.push(Api.shortPath(resources[i], root.home))
    var text = parts.join(", ")
    if (resources.length > 3) text += " +" + (resources.length - 3)
    if (permission.message) text = text ? (text + " — " + permission.message) : permission.message
    return Api.truncate(text, 180)
  }

  // ---------------------------------------------------------- event stream

  function handleEventLine(line) {
    var ev = Api.parseEventLine(line)
    if (!ev || !ev.type) return
    root.handleEvent(ev)
  }

  function handleEvent(ev) {
    var type = String(ev.type || "")
    var data = ev.data && typeof ev.data === "object" ? ev.data : {}

    if (type === "server.connected") {
      root.eventsConnected = true
      return
    }
    if (type === "bridge.connecting" || type === "bridge.disconnected") {
      root.eventsConnected = false
      return
    }
    if (type === "permission.asked") {
      if (data.sessionID === root.currentSessionId) root.addPermission(data)
      return
    }
    if (type === "permission.replied") {
      if (data.sessionID === root.currentSessionId) root.removePermission(data.requestID)
      return
    }
    if (type === "session.created" || type === "session.deleted" || type === "session.forked"
        || type === "session.archived" || type === "session.unarchived" || type === "session.moved") {
      root.scheduleSessionsRefresh()
      return
    }
    if (type === "session.renamed") {
      if (data.sessionID) root.patchSession(data.sessionID, { title: String(data.title || "") })
      root.scheduleSessionsRefresh()
      return
    }
    if (type === "session.model.selected") {
      if (data.sessionID && data.model) root.setCurrentModelRef(data.model)
      return
    }

    var sid = data.sessionID
    if (!sid || sid !== root.currentSessionId) return

    if (type === "session.execution.started") {
      root.busy = true
      root.scheduleScroll()
      return
    }
    if (type === "session.execution.succeeded" || type === "session.execution.failed"
        || type === "session.execution.interrupted") {
      root.busy = false
      // The live step stays on screen until a reload brings it back as
      // persisted history; a failed or interrupted step may never persist.
      root.reloadMessages({ step: root.liveStepId, force: true })
      root.scheduleSessionsRefresh()
      if (type === "session.execution.failed") root.showNotice(strings.t("notice.turnFailedShort"))
      return
    }
    if (type === "session.step.started") {
      root.busy = true
      root.startLiveStep(String(data.assistantMessageID || ""))
      root.scheduleScroll()
      return
    }
    if (type === "session.reasoning.started" || type === "session.reasoning.delta") {
      root.busy = true
      root.setLiveThinking(String(data.assistantMessageID || ""), true)
      return
    }
    if (type === "session.reasoning.ended") {
      root.setLiveThinking(String(data.assistantMessageID || ""), false)
      return
    }
    if (type === "session.text.started") {
      root.busy = true
      root.startLiveStep(String(data.assistantMessageID || ""))
      root.setLiveThinking(String(data.assistantMessageID || ""), false)
      return
    }
    if (type === "session.text.delta") {
      root.busy = true
      root.appendLiveText(String(data.assistantMessageID || ""), String(data.delta || ""))
      root.scheduleScroll()
      return
    }
    if (type === "session.text.ended") {
      root.setLiveText(String(data.assistantMessageID || ""), String(data.text || ""))
      root.scheduleScroll()
      return
    }
    if (type === "session.tool.input.started") {
      root.busy = true
      root.ensureLiveTool(String(data.assistantMessageID || ""), String(data.id || ""), String(data.name || "tool"))
      root.scheduleScroll()
      return
    }
    if (type === "session.tool.called") {
      root.updateLiveTool(String(data.id || ""), {
        summary: Api.toolSummary("", data.input, root.home),
        status: "running"
      })
      root.scheduleScroll()
      return
    }
    if (type === "session.tool.success") {
      root.updateLiveTool(String(data.id || ""), { status: "done" })
      return
    }
    if (type === "session.tool.failed") {
      root.updateLiveTool(String(data.id || ""), { status: "error" })
      return
    }
    if (type === "session.step.ended") {
      // The live step is retired only once the reload has the persisted
      // message in hand and replaces the list in the same turn; removing it
      // here first is what used to make the text blink out at step end.
      root.reloadMessages({ step: String(data.assistantMessageID || "") })
      return
    }
    if (type === "session.step.failed") {
      var message = Api.eventErrorText(data)
      if (message) root.lastError = message
      root.showNotice(message ? strings.t("notice.turnFailed").arg(message) : strings.t("notice.turnFailedShort"))
      root.reloadMessages({ step: String(data.assistantMessageID || ""), force: true })
      return
    }
    if (type === "session.retry.scheduled") {
      root.showNotice(strings.t("notice.retrying"))
      return
    }
    if (type === "session.idle") {
      // The idle marker is persisted with the turn; a full reload here is a
      // cheap safety net for a missed execution.succeeded.
      if (root.busy) root.busy = false
      root.reloadMessages({ step: root.liveStepId, force: true })
      return
    }
  }

  // ---- the in-flight step

  function clearLive() {
    if (root.liveStepId !== "") root.liveStepId = ""
    if (root.liveText !== "") root.liveText = ""
    if (root.liveThinking) root.liveThinking = false
    if (root.liveTools.length > 0) root.liveTools = []
  }

  function startLiveStep(stepId) {
    if (!stepId || root.liveStepId === stepId) return
    root.liveStepId = stepId
    root.liveText = ""
    root.liveThinking = false
    if (root.liveTools.length > 0) root.liveTools = []
  }

  function setLiveThinking(stepId, thinking) {
    if (!stepId) return
    if (root.liveStepId !== stepId) {
      if (!thinking) return
      root.startLiveStep(stepId)
    }
    if (root.liveThinking !== thinking) root.liveThinking = thinking
  }

  function appendLiveText(stepId, delta) {
    if (!stepId || !delta) return
    if (root.liveStepId !== stepId) root.startLiveStep(stepId)
    // The only assignment per streamed token: one Text's binding updates and
    // the ListView model and every other row stay untouched.
    root.liveText = root.liveText + delta
    if (root.liveThinking) root.liveThinking = false
  }

  function setLiveText(stepId, text) {
    if (!stepId) return
    if (root.liveStepId !== stepId) root.startLiveStep(stepId)
    if (root.liveText !== text) root.liveText = text
    if (root.liveThinking) root.liveThinking = false
  }

  function ensureLiveTool(stepId, toolId, name) {
    if (!toolId) return
    if (stepId && root.liveStepId !== stepId) root.startLiveStep(stepId)
    var tools = root.liveTools
    for (var i = 0; i < tools.length; i++) {
      if (tools[i].id === toolId) {
        if (tools[i].name !== name) root.updateLiveTool(toolId, { name: name })
        return
      }
    }
    var next = tools.slice()
    next.push({ id: toolId, name: name || "tool", summary: "", status: "running" })
    root.liveTools = next
  }

  function updateLiveTool(toolId, patch) {
    if (!toolId) return
    for (var i = 0; i < root.liveTools.length; i++) {
      var it = root.liveTools[i]
      if (it.id !== toolId) continue
      var next = root.liveTools.slice()
      var copy = {}
      for (var k in it) copy[k] = it[k]
      for (var p in patch) copy[p] = patch[p]
      next[i] = copy
      root.liveTools = next
      return
    }
  }

  // ------------------------------------------------------------- scrolling

  function scheduleScroll() {
    // At most one pin-to-bottom per event loop turn, however fast tokens come.
    if (!root.followTail || root.scrollScheduled) return
    root.scrollScheduled = true
    Qt.callLater(function() {
      root.scrollScheduled = false
      if (root.followTail && root.opened && root.view === "chat" && transcript.visible) transcript.positionViewAtEnd()
    })
  }

  // ------------------------------------------------------------ sub-views

  function openView(name) {
    if (name === root.view) {
      root.handleEscape()
      return
    }
    if (!root.serviceOk) {
      root.showNotice(strings.t("notice.offline"))
      return
    }
    root.view = name
    root.listQuery = ""
    root.listIndex = -1
    listFilter.text = ""
    root.rebuildList(true)
    root.focusActiveView()
    if (name === "sessions" || name === "projects") root.refreshSessions()
    if (name === "models") {
      root.loadModels(function() {
        if (root.view === "models") root.rebuildList(false)
      })
    }
  }

  function loadModels(callback) {
    root.apiCall("GET", "/api/model", null, function(res) {
      if (!res.ok) {
        if (res.status === 0) root.serviceOk = false
        return
      }
      root.models = res.data && Array.isArray(res.data.data) ? res.data.data : []
      root.modelsLoaded = true
      if (callback) callback()
    })
    // The service default is what a session without a model of its own runs on.
    root.apiCall("GET", "/api/model/default", null, function(res) {
      if (!res.ok) return
      var m = res.data && res.data.data ? res.data.data : null
      if (m && (m.modelID || m.id) && m.providerID) {
        root.defaultModel = { id: String(m.modelID || m.id), providerID: String(m.providerID) }
      }
    })
  }

  function rebuildList(preferCurrent) {
    var oldRows = root.listRows
    var oldKey = root.listIndex >= 0 && root.listIndex < oldRows.length && oldRows[root.listIndex] ? String(oldRows[root.listIndex].key || "") : ""
    var now = Date.now()
    var rows = []
    if (root.view === "sessions") {
      rows = Api.buildSessionRows(root.sessions, root.listQuery, root.home, now, root.currentSessionId)
    } else if (root.view === "models") {
      rows = Api.buildModelRows(root.models, root.listQuery, root.modelRef())
    } else if (root.view === "projects") {
      rows = Api.buildProjectRows(root.sessions, root.home, root.defaultProjectDir)
    }
    var idx = -1
    if (!preferCurrent && oldKey) {
      for (var i = 0; i < rows.length; i++) {
        if (rows[i].selectable && String(rows[i].key || "") === oldKey) { idx = i; break }
      }
    }
    if (idx < 0) {
      for (var j = 0; j < rows.length; j++) {
        if (!rows[j].selectable) continue
        if (idx < 0) idx = j
        if (preferCurrent && rows[j].current) { idx = j; break }
      }
    }
    root.listRows = rows
    root.listIndex = idx
    if (idx >= 0) {
      Qt.callLater(function() {
        if (root.listIndex === idx && listView.visible) listView.positionViewAtIndex(idx, ListView.Contain)
      })
    }
  }

  function setListQuery(text) {
    if (root.listQuery === text) return
    root.listQuery = text
    root.rebuildList(false)
  }

  function moveListSelection(delta) {
    var rows = root.listRows
    if (!rows || rows.length === 0) return
    var i = root.listIndex
    if (i < 0 || i >= rows.length) i = delta > 0 ? -1 : 0
    for (var step = 0; step < rows.length; step++) {
      i = (i + delta + rows.length) % rows.length
      if (rows[i] && rows[i].selectable) {
        root.listIndex = i
        listView.positionViewAtIndex(i, ListView.Contain)
        return
      }
    }
  }

  function activateListRow() {
    var row = root.listIndex >= 0 && root.listIndex < root.listRows.length ? root.listRows[root.listIndex] : null
    if (!row || !row.selectable) return
    if (row.kind === "session") {
      root.selectSession(row.id, true)
    } else if (row.kind === "model") {
      root.applyModel(row)
    } else if (row.kind === "project") {
      root.createSession(row.dir)
    }
  }

  function applyModel(row) {
    if (!row || !row.modelID || !row.providerID) return
    var ref = { id: String(row.modelID), providerID: String(row.providerID) }
    root.preferredModel = ref
    if (!root.currentSessionId) {
      root.view = "chat"
      root.showNotice(strings.t("notice.modelForNewChats"))
      root.focusActiveView()
      return
    }
    var sid = root.currentSessionId
    var previous = root.currentSession && root.currentSession.model ? root.currentSession.model : null
    root.setCurrentModelRef(ref)
    root.view = "chat"
    root.listQuery = ""
    root.listIndex = -1
    root.focusActiveView()
    root.apiCall("POST", "/api/session/" + encodeURIComponent(sid) + "/model", JSON.stringify({ model: ref }), function(res) {
      if (!res.ok) {
        if (previous && sid === root.currentSessionId) root.setCurrentModelRef(previous)
        root.showNotice(strings.t("notice.modelFailed").arg(res.error))
        return
      }
      // The session.model.selected event confirms it; keep the list in step
      // even if the event is not seen.
      root.patchSession(sid, { model: ref })
    })
  }

  function listRowTitle(row) {
    if (!row) return ""
    if (row.kind === "session") return row.title || ""
    if (row.kind === "model") return row.name || ""
    if (row.kind === "project") return row.label || ""
    return ""
  }

  function listRowTrailing(row) {
    if (!row) return ""
    if (row.kind === "session") return (row.current ? "\u{F012C}  " : "") + (row.time || "")
    if (row.kind === "model") return (row.current ? "\u{F012C}  " : "") + (row.provider || "")
    if (row.kind === "project") {
      if (row.count > 0) return strings.tn("projects.chats", row.count).arg(Commons.I18n.formatNumber(row.count))
      return strings.t("projects.new")
    }
    return ""
  }

  function listEmptyText() {
    if (root.view === "projects") return strings.t("projects.empty")
    if (root.view === "sessions") return strings.t("sessions.empty")
    if (root.view === "models") return strings.t("models.empty")
    return ""
  }

  // ------------------------------------------------------------- dictation

  function runWhisperStatus() {
    if (!whisperStatusProc.running && !whisperCmdProc.running) whisperStatusProc.running = true
  }

  function applyWhisperStatus(data) {
    root.whisperReady = data.ready !== false
    var phase = String(data.phase || "idle")
    root.whisperPhase = phase
    root.dictating = root.dictationActive

    var last = data.last && typeof data.last === "object" ? data.last : null
    var createdAt = last ? (Number(last.createdAt) || 0) : 0
    if (root.whisperBaselineAt < 0) {
      // On the first status after opening: ignore dictations that finished
      // earlier, but pick up one that is running right now when it ends.
      root.whisperBaselineAt = root.dictationActive ? 0 : createdAt
      return
    }
    if (phase === "cancelled") root.whisperCancelled = true
    if (!root.dictationActive && createdAt > root.whisperBaselineAt) {
      root.whisperBaselineAt = createdAt
      root.requestWhisperRead(createdAt)
    }
  }

  function requestWhisperRead(createdAt) {
    if (whisperReadProc.running) {
      root.whisperReadQueuedAt = createdAt
      return
    }
    root.whisperReadTargetAt = createdAt
    whisperReadProc.running = true
  }

  function toggleDictation() {
    if (whisperCmdProc.running) return
    if (!root.whisperReady) {
      root.showNotice(strings.t("notice.dictationUnavailable"))
      root.runWhisperStatus()
      return
    }
    if (root.recording) {
      whisperCmdProc.command = ["superwhisper", "stop"]
      root.whisperPhase = "stopping"
    } else if (root.whisperPhase === "idle" || root.whisperPhase === "cancelled") {
      whisperCmdProc.command = ["superwhisper", "start"]
      root.whisperPhase = "starting"
    } else {
      return
    }
    root.whisperGeneration += 1
    root.dictating = true
    whisperCmdProc.running = true
  }

  // -------------------------------------------------------- transcript UI

  function toolLineText(d) {
    if (!d) return ""
    var glyph = d.status === "done" ? "\u{F012C}" : (d.status === "error" ? "\u{F0156}" : "\u{F09DF}")
    var name = String(d.name || "tool")
    return glyph + " " + name + (d.summary ? "  " + d.summary : "")
  }

  // ----------------------------------------------------------- processes

  Process {
    id: apiProc
    property string payload: ""
    onStarted: {
      if (stdinEnabled) {
        write(payload)
        payload = ""
        stdinEnabled = false
      }
    }
    stdout: StdioCollector { id: apiOut; waitForEnd: true }
    stderr: StdioCollector { id: apiErr; waitForEnd: true }
    onExited: function(exitCode) {
      var item = root.apiActive
      root.apiActive = null
      var result
      if (exitCode !== 0) {
        result = { ok: false, status: 0, data: null, error: "curl exited " + exitCode }
      } else {
        result = Api.parseApiResponse(String(apiOut.text || ""))
      }
      var cb = item ? item.cb : null
      if (cb) {
        try { cb(result) } catch (e) { console.warn("opencode-chat: callback failed:", e) }
      }
      Qt.callLater(root.pumpApi)
    }
  }

  Process {
    id: eventsProc
    stdout: SplitParser {
      onRead: function(line) { root.handleEventLine(line) }
    }
    onExited: {
      root.eventsConnected = false
      eventsRestart.restart()
    }
  }

  Process {
    id: whisperStatusProc
    property int generation: 0
    command: ["superwhisper", "status"]
    stdout: StdioCollector { id: whisperStatusOut; waitForEnd: true }
    stderr: StdioCollector { waitForEnd: true }
    onExited: function(exitCode) {
      // A poll launched before the last start/stop command is stale.
      if (whisperStatusProc.generation !== root.whisperGeneration) return
      if (exitCode !== 0) {
        root.whisperReady = false
        return
      }
      var data = null
      try { data = JSON.parse(String(whisperStatusOut.text || "")) } catch (e) { data = null }
      if (data && typeof data === "object") root.applyWhisperStatus(data)
    }
  }

  Process {
    id: whisperReadProc
    command: ["superwhisper", "read"]
    stdout: StdioCollector { id: whisperReadOut; waitForEnd: true }
    stderr: StdioCollector { waitForEnd: true }
    onExited: function(exitCode) {
      if (exitCode === 0) {
        var data = null
        try { data = JSON.parse(String(whisperReadOut.text || "")) } catch (e) { data = null }
        var d = Api.extractDictation(data)
        if (root.whisperReadTargetAt <= 0 || d.createdAt === root.whisperReadTargetAt) {
          if (d.text) {
            // Superwhisper also pastes the finished dictation into whatever
            // text field has focus (through fcitx5), so when our input box
            // had focus the text is already there; do not add it twice.
            var delivered = d.delivery === "pasted" || d.delivery === "typed"
            var pastedIntoBox = delivered && root.inputText.indexOf(d.text) >= 0
            if (root.view !== "chat" && listFilter.text.indexOf(d.text) >= 0) {
              // A list's search field had focus: undo the paste there and let
              // the text land in the message box for when the chat returns.
              listFilter.text = ""
              root.setListQuery("")
              pastedIntoBox = false
            }
            if (!pastedIntoBox) root.inputText = Api.appendDictation(root.inputText, d.text)
            root.notice = ""
            root.focusInput()
          }
          // A dictation the user cancelled (a key press or Esc) leaves no
          // text and no warning; that is not worth a notice.
          if (!(d.text === "" && !d.warning && root.whisperCancelled)) {
            if (d.warning || !d.text) root.showNotice(d.warning || strings.t("notice.noSpeech"))
          }
        }
      }
      root.whisperCancelled = false
      if (root.whisperReadQueuedAt > 0) {
        var queuedAt = root.whisperReadQueuedAt
        root.whisperReadQueuedAt = 0
        root.requestWhisperRead(queuedAt)
      }
    }
  }

  Process {
    id: whisperCmdProc
    stdout: StdioCollector { waitForEnd: true }
    stderr: StdioCollector { waitForEnd: true }
    onExited: function(exitCode) {
      if (exitCode !== 0) root.showNotice(strings.t("notice.dictationUnavailable"))
      Qt.callLater(root.runWhisperStatus)
    }
  }

  Timer {
    id: eventsRestart
    interval: 1500
    repeat: false
    onTriggered: root.startEvents()
  }

  Timer {
    id: sessionsRefreshTimer
    interval: 500
    repeat: false
    onTriggered: root.refreshSessions()
  }

  Timer {
    id: noticeTimer
    interval: 5000
    repeat: false
    onTriggered: root.notice = ""
  }

  Timer {
    id: whisperTimer
    interval: 650
    repeat: true
    running: root.opened || root.dictating
    onTriggered: root.runWhisperStatus()
  }

  function startEvents() {
    if (eventsProc.running) return
    eventsProc.command = ["bash", root.sourceDir + "/scripts/events.sh"]
    eventsProc.running = true
  }

  Component.onCompleted: {
    Qt.callLater(function() {
      root.startEvents()
    })
  }

  // ------------------------------------------------------------- overlay

  OverlayWindow {
    id: panel
    shown: root.opened
    WlrLayershell.namespace: "omarchy-opencode-chat"
    onShownChanged: {
      if (panel.shown) Qt.callLater(root.focusActiveView)
    }

    // Light scrim, just enough to settle the eye; clicking it dismisses.
    Rectangle {
      anchors.fill: parent
      color: root.scrim
      opacity: 0.4
    }

    MouseArea {
      anchors.fill: parent
      onClicked: root.dismiss()
    }

    BorderSurface {
      id: card
      width: Math.min(Style.space(470), panel.width - 2 * root.rightGap)
      height: Math.min(Style.space(640), panel.height - root.topGap - root.bottomGap)
      anchors.top: parent.top
      anchors.topMargin: root.topGap
      anchors.right: parent.right
      anchors.rightMargin: root.rightGap
      color: root.background
      radius: root.cornerRadius
      borderSpec: root.borderSpec
      padding: root.cardPadding

      MouseArea {
        anchors.fill: parent
        onClicked: {}
      }

      Item {
        id: content
        anchors.fill: parent
        anchors.topMargin: card.contentTopInset
        anchors.rightMargin: card.contentRightInset
        anchors.bottomMargin: card.contentBottomInset
        anchors.leftMargin: card.contentLeftInset

        // ---- header
        Item {
          id: header
          anchors.top: parent.top
          anchors.left: parent.left
          anchors.right: parent.right
          height: headerCol.height

          Column {
            id: headerCol
            width: parent.width
            spacing: Style.spacing.sm

            Item {
              width: parent.width
              height: Style.spacing.controlHeight

              // Back button in sub-views, chat glyph in the chat view.
              PanelActionButton {
                id: backButton
                visible: root.view !== "chat"
                anchors.left: parent.left
                anchors.verticalCenter: parent.verticalCenter
                iconText: "\u{F004D}"
                tooltipText: strings.t("back.tooltip")
                foreground: root.mutedForeground
                hoverColor: root.selectedText
                fontFamily: root.fontFamily
                onClicked: root.handleEscape()
              }

              Text {
                id: chatGlyph
                visible: root.view === "chat"
                anchors.left: parent.left
                anchors.leftMargin: Style.space(4)
                anchors.verticalCenter: parent.verticalCenter
                textFormat: Text.PlainText
                text: "\u{F0EDE}"
                color: root.selectedText
                font.family: root.fontFamily
                font.pixelSize: Style.font.iconLarge
              }

              Text {
                id: headerTitleText
                visible: root.view === "chat"
                anchors.left: chatGlyph.visible ? chatGlyph.right : parent.left
                anchors.leftMargin: chatGlyph.visible ? Style.spacing.lg : 0
                anchors.right: chatButtons.left
                anchors.rightMargin: Style.spacing.lg
                anchors.verticalCenter: parent.verticalCenter
                textFormat: Text.PlainText
                text: root.headerTitle
                color: root.foreground
                font.family: root.fontFamily
                font.pixelSize: Style.font.title
                font.bold: true
                elide: Text.ElideRight
              }

              Text {
                id: subviewTitle
                visible: root.view !== "chat"
                anchors.left: backButton.right
                anchors.leftMargin: Style.spacing.sm
                anchors.verticalCenter: parent.verticalCenter
                textFormat: Text.PlainText
                text: root.headerTitle
                color: root.foreground
                font.family: root.fontFamily
                font.pixelSize: Style.font.title
                font.bold: true
              }

              FilterInput {
                id: listFilter
                visible: root.view !== "chat"
                anchors.left: subviewTitle.right
                anchors.leftMargin: Style.spacing.lg
                anchors.right: parent.right
                anchors.verticalCenter: parent.verticalCenter
                keyHandler: listKeys
                focus: root.view !== "chat"
                color: root.foreground
                selectionColor: Util.alpha(Commons.Color.accent, 0.4)
                selectedTextColor: root.foreground
                font.family: root.fontFamily
                font.pixelSize: Style.font.body
                onTextChanged: root.setListQuery(listFilter.text)
              }

              Text {
                anchors.left: listFilter.left
                anchors.right: listFilter.right
                anchors.verticalCenter: listFilter.verticalCenter
                visible: listFilter.visible && listFilter.text === "" && !listFilter.preeditText
                textFormat: Text.PlainText
                text: root.view === "sessions" ? strings.t("sessions.search")
                  : root.view === "models" ? strings.t("models.search") : strings.t("projects.search")
                color: root.faintForeground
                font.family: root.fontFamily
                font.pixelSize: Style.font.body
                elide: Text.ElideRight
              }

              Row {
                id: chatButtons
                visible: root.view === "chat"
                anchors.right: parent.right
                anchors.verticalCenter: parent.verticalCenter
                spacing: Style.spacing.xs

                PanelActionButton {
                  iconText: "\u{F0415}"
                  tooltipText: strings.t("newChat.tooltip")
                  foreground: root.mutedForeground
                  hoverColor: root.selectedText
                  fontFamily: root.fontFamily
                  onClicked: root.openView("projects")
                }
                PanelActionButton {
                  iconText: "\u{F02DA}"
                  tooltipText: strings.t("sessions.tooltip")
                  foreground: root.mutedForeground
                  hoverColor: root.selectedText
                  fontFamily: root.fontFamily
                  onClicked: root.openView("sessions")
                }
              }
            }

            // Second header line: project and model chip in the chat view,
            // reconnection note while the event stream is down.
            Item {
              width: parent.width
              height: visible ? Style.spacing.controlHeight : 0
              visible: root.view === "chat"

              Row {
                anchors.left: parent.left
                anchors.leftMargin: Style.space(4)
                anchors.right: modelChip.left
                anchors.rightMargin: Style.spacing.lg
                anchors.verticalCenter: parent.verticalCenter
                spacing: Style.spacing.sm

                Text {
                  anchors.verticalCenter: parent.verticalCenter
                  textFormat: Text.PlainText
                  text: root.headerSubtitle
                  color: root.mutedForeground
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.bodySmall
                  elide: Text.ElideMiddle
                  width: Math.min(implicitWidth, Math.max(0, modelChip.x - Style.space(16)))
                }

                Text {
                  anchors.verticalCenter: parent.verticalCenter
                  visible: !root.eventsConnected && root.serviceOk
                  textFormat: Text.PlainText
                  text: "· " + strings.t("notice.offline")
                  color: Commons.Color.urgent
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.caption
                  elide: Text.ElideRight
                }
              }

              ActionButton {
                id: modelChip
                anchors.right: parent.right
                anchors.verticalCenter: parent.verticalCenter
                visible: root.currentModelName !== ""
                iconText: "\u{F09D1}"
                label: root.currentModelName
                labelMaxWidth: Math.max(Style.space(90), card.width * 0.5)
                foreground: root.mutedForeground
                fontFamily: root.fontFamily
                fontSize: Style.font.bodySmall
                onClicked: root.openView("models")
              }
            }
          }
        }

        // ---- footer (chat view only)
        Item {
          id: footer
          anchors.bottom: parent.bottom
          anchors.left: parent.left
          anchors.right: parent.right
          height: footerCol.visible ? footerCol.height : 0

          Column {
            id: footerCol
            width: parent.width
            spacing: Style.spacing.md
            visible: root.view === "chat" && root.serviceOk

            Repeater {
              model: root.permissions

              delegate: Rectangle {
                id: permCard
                required property var modelData
                width: footerCol.width
                height: permCol.implicitHeight + Style.space(20)
                radius: root.cornerRadius
                color: root.fieldFill
                border.width: Style.spacing.hairline
                border.color: Util.alpha(Commons.Color.urgent, 0.45)

                Column {
                  id: permCol
                  x: Style.space(10)
                  y: Style.space(10)
                  width: parent.width - Style.space(20)
                  spacing: Style.spacing.sm

                  Text {
                    width: parent.width
                    textFormat: Text.PlainText
                    text: strings.t("permissions.title") + " · " + permCard.modelData.action
                    color: Commons.Color.urgent
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.bodySmall
                    font.bold: true
                    elide: Text.ElideRight
                  }
                  Text {
                    width: parent.width
                    visible: root.permissionDetail(permCard.modelData) !== ""
                    textFormat: Text.PlainText
                    text: root.permissionDetail(permCard.modelData)
                    color: root.foreground
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.bodySmall
                    wrapMode: Text.Wrap
                    maximumLineCount: 3
                    elide: Text.ElideRight
                  }
                  Row {
                    spacing: Style.spacing.sm
                    ActionButton {
                      label: strings.t("permissions.allow")
                      emphasized: true
                      foreground: root.foreground
                      fontFamily: root.fontFamily
                      fontSize: Style.font.bodySmall
                      onClicked: root.replyPermission(permCard.modelData, "once")
                    }
                    ActionButton {
                      label: strings.t("permissions.always")
                      foreground: root.foreground
                      fontFamily: root.fontFamily
                      fontSize: Style.font.bodySmall
                      onClicked: root.replyPermission(permCard.modelData, "always")
                    }
                    ActionButton {
                      label: strings.t("permissions.deny")
                      foreground: root.mutedForeground
                      fontFamily: root.fontFamily
                      fontSize: Style.font.bodySmall
                      onClicked: root.replyPermission(permCard.modelData, "reject")
                    }
                  }
                }
              }
            }

            Text {
              visible: root.notice !== ""
              width: parent.width
              textFormat: Text.PlainText
              text: root.notice
              color: Commons.Color.urgent
              font.family: root.fontFamily
              font.pixelSize: Style.font.bodySmall
              elide: Text.ElideRight
            }

            Row {
              id: inputRow
              width: parent.width
              height: inputBox.height
              spacing: Style.spacing.sm

              Rectangle {
                id: inputBox
                anchors.verticalCenter: parent.verticalCenter
                width: inputRow.width - micButton.width - sendButton.width - 2 * inputRow.spacing
                height: Style.space(36)
                radius: Style.cornerRadius
                color: root.fieldFill
                border.width: Style.spacing.hairline
                border.color: chatInput.activeFocus ? Util.alpha(Commons.Color.accent, 0.55) : root.fieldBorder

                TextInput {
                  id: chatInput
                  anchors.fill: parent
                  anchors.leftMargin: Style.space(10)
                  anchors.rightMargin: Style.space(10)
                  focus: root.view === "chat" && root.serviceOk
                  clip: true
                  color: root.foreground
                  selectionColor: Util.alpha(Commons.Color.accent, 0.4)
                  selectedTextColor: root.foreground
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.body
                  verticalAlignment: TextInput.AlignVCenter
                  onTextChanged: if (chatInput.text !== root.inputText) root.inputText = chatInput.text
                  onAccepted: root.sendPrompt()
                  Keys.onPressed: function(event) {
                    // Alt and Super chords are shortcuts, never text.
                    if (event.modifiers & (Qt.AltModifier | Qt.MetaModifier)) event.accepted = true
                  }
                }

                Text {
                  anchors.left: chatInput.left
                  anchors.right: chatInput.right
                  anchors.verticalCenter: parent.verticalCenter
                  visible: root.inputText === "" && !chatInput.preeditText
                  textFormat: Text.PlainText
                  text: root.inputPlaceholder
                  color: root.faintForeground
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.body
                  elide: Text.ElideRight
                }
              }

              PanelActionButton {
                id: micButton
                anchors.verticalCenter: parent.verticalCenter
                size: Style.space(32) | 1
                iconText: root.recording ? "\u{F04DB}" : "\u{F036C}"
                tooltipText: !root.whisperReady ? strings.t("mic.unavailable") : (root.recording ? strings.t("mic.stop") : strings.t("mic.dictate"))
                foreground: root.whisperReady ? (root.recording ? root.selectedText : root.mutedForeground) : root.faintForeground
                hoverColor: root.selectedText
                fontFamily: root.fontFamily
                onClicked: root.toggleDictation()
              }

              PanelActionButton {
                id: sendButton
                anchors.verticalCenter: parent.verticalCenter
                size: Style.space(32) | 1
                enabled: root.inputText.trim().length > 0 && root.serviceOk
                iconText: "\u{F048A}"
                tooltipText: strings.t("send.tooltip")
                foreground: root.mutedForeground
                hoverColor: root.selectedText
                fontFamily: root.fontFamily
                onClicked: root.sendPrompt()
              }
            }
          }
        }

        // ---- body
        Item {
          id: body
          anchors.top: header.bottom
          anchors.topMargin: Style.spacing.lg
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.bottom: footer.top
          anchors.bottomMargin: Style.spacing.lg

          // Chat transcript
          ListView {
            id: transcript
            anchors.fill: parent
            visible: root.view === "chat" && root.serviceOk && !root.transcriptEmpty
            clip: true
            model: root.messages
            spacing: Style.space(9)
            boundsBehavior: Flickable.StopAtBounds
            reuseItems: false
            onAtYEndChanged: if (atYEnd) root.followTail = true
            onMovementEnded: root.followTail = transcript.atYEnd

            WheelHandler {
              acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
              target: null
              onWheel: function(event) { Util.wheelScroll(transcript, event, Style.space(60)) }
            }

            delegate: Item {
              id: msgRoot
              required property int index
              required property var modelData
              width: ListView.view ? ListView.view.width : 0
              height: msgCol.implicitHeight

              Column {
                id: msgCol
                width: parent.width
                spacing: Style.spacing.xs

                // Your message: a bubble on the right.
                Item {
                  visible: msgRoot.modelData.kind === "user"
                  width: parent.width
                  height: bubble.height

                  Rectangle {
                    id: bubble
                    readonly property real padX: Style.space(10)
                    readonly property real padY: Style.space(7)
                    readonly property real maxWidth: Math.max(Style.space(120), msgRoot.width * 0.84)
                    anchors.right: parent.right
                    width: Math.min(bubbleText.implicitWidth + padX * 2, maxWidth)
                    height: bubbleText.implicitHeight + padY * 2
                    radius: Style.cornerRadius
                    color: Util.alpha(Commons.Color.accent, 0.16)

                    Text {
                      id: bubbleText
                      x: bubble.padX
                      y: bubble.padY
                      width: Math.min(implicitWidth, bubble.maxWidth - bubble.padX * 2)
                      textFormat: Text.PlainText
                      text: msgRoot.modelData.kind === "user" ? msgRoot.modelData.text : ""
                      color: root.foreground
                      font.family: root.fontFamily
                      font.pixelSize: Style.font.body
                      wrapMode: Text.Wrap
                      lineHeight: 1.12
                    }
                  }
                }

                // Assistant text.
                Text {
                  visible: msgRoot.modelData.kind === "assistant"
                  width: parent.width
                  textFormat: Text.PlainText
                  text: msgRoot.modelData.kind === "assistant" ? String(msgRoot.modelData.text || "") : ""
                  color: root.foreground
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.body
                  wrapMode: Text.Wrap
                  lineHeight: 1.14
                }

                // Tool activity: one slim line per call.
                Text {
                  visible: msgRoot.modelData.kind === "tool"
                  width: parent.width
                  textFormat: Text.PlainText
                  text: root.toolLineText(msgRoot.modelData)
                  color: msgRoot.modelData.status === "error" ? Commons.Color.urgent : root.mutedForeground
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.bodySmall
                  elide: Text.ElideRight
                }
              }
            }

            // The in-flight step. It lives outside the model so a streamed
            // token only reflows this one Text instead of rebuilding every
            // delegate in the transcript, and so it can hand over to the
            // persisted message without a blank frame.
            footer: Item {
              id: liveFooter
              readonly property int gap: Style.space(9)
              width: transcript.width
              height: root.liveVisible
                ? liveCol.height + (root.messages.length > 0 ? gap : 0) : 0

              Column {
                id: liveCol
                y: root.messages.length > 0 ? liveFooter.gap : 0
                width: parent.width
                spacing: Style.spacing.xs

                Repeater {
                  model: root.liveTools

                  delegate: Text {
                    required property var modelData
                    width: liveCol.width
                    textFormat: Text.PlainText
                    text: root.toolLineText(modelData)
                    color: modelData.status === "error" ? Commons.Color.urgent : root.mutedForeground
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.bodySmall
                    elide: Text.ElideRight
                  }
                }

                Text {
                  visible: root.liveLine !== ""
                  width: liveCol.width
                  textFormat: Text.PlainText
                  text: root.liveLine
                  color: root.liveLineMuted ? root.mutedForeground : root.foreground
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.body
                  font.italic: root.liveLineMuted
                  wrapMode: Text.Wrap
                  lineHeight: 1.14
                }
              }
            }
          }

          // Empty states for the chat view.
          Column {
            anchors.centerIn: parent
            width: Math.min(parent.width - Style.space(40), Style.space(300))
            spacing: Style.spacing.lg
            visible: root.view === "chat" && root.serviceOk && root.transcriptEmpty

            Text {
              width: parent.width
              horizontalAlignment: Text.AlignHCenter
              textFormat: Text.PlainText
              text: "\u{F0EDE}"
              color: root.selectedText
              opacity: 0.85
              font.family: root.fontFamily
              font.pixelSize: Style.font.display
            }
            Text {
              width: parent.width
              horizontalAlignment: Text.AlignHCenter
              textFormat: Text.PlainText
              text: root.currentSessionId ? strings.t("empty.noMessages.title") : strings.t("empty.noChats.title")
              color: root.foreground
              font.family: root.fontFamily
              font.pixelSize: Style.font.title
              font.bold: true
            }
            Text {
              width: parent.width
              horizontalAlignment: Text.AlignHCenter
              textFormat: Text.PlainText
              text: root.currentSessionId ? strings.t("empty.noMessages.hint") : strings.t("empty.noChats.hint")
              color: root.mutedForeground
              font.family: root.fontFamily
              font.pixelSize: Style.font.body
              wrapMode: Text.Wrap
            }
          }

          // Service unavailable.
          Column {
            anchors.centerIn: parent
            width: Math.min(parent.width - Style.space(40), Style.space(300))
            spacing: Style.spacing.lg
            visible: root.view === "chat" && !root.serviceOk

            Text {
              width: parent.width
              horizontalAlignment: Text.AlignHCenter
              textFormat: Text.PlainText
              text: "\u{F0159}"
              color: Commons.Color.urgent
              font.family: root.fontFamily
              font.pixelSize: Style.font.display
            }
            Text {
              width: parent.width
              horizontalAlignment: Text.AlignHCenter
              textFormat: Text.PlainText
              text: strings.t("offline.title")
              color: root.foreground
              font.family: root.fontFamily
              font.pixelSize: Style.font.title
              font.bold: true
            }
            Text {
              width: parent.width
              horizontalAlignment: Text.AlignHCenter
              textFormat: Text.PlainText
              text: strings.t("offline.hint")
              color: root.mutedForeground
              font.family: root.fontFamily
              font.pixelSize: Style.font.body
              wrapMode: Text.Wrap
            }
            ActionButton {
              anchors.horizontalCenter: parent.horizontalCenter
              label: strings.t("retry")
              emphasized: true
              foreground: root.foreground
              fontFamily: root.fontFamily
              onClicked: root.ensureService()
            }
          }

          // List sub-views (chats, models, projects)
          Item {
            anchors.fill: parent
            visible: root.view !== "chat"

            ListView {
              id: listView
              anchors.fill: parent
              visible: root.listRows.length > 0
              model: root.listRows
              clip: true
              spacing: Style.space(2)
              boundsBehavior: Flickable.StopAtBounds
              onCountChanged: if (root.listIndex >= 0) positionViewAtIndex(root.listIndex, ListView.Contain)

              WheelHandler {
                acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
                target: null
                onWheel: function(event) { Util.wheelScroll(listView, event, Style.space(60)) }
              }

              delegate: Item {
                id: rowRoot
                required property int index
                required property var modelData
                readonly property bool isHeader: modelData.kind === "header"
                readonly property bool isSelected: index === root.listIndex
                width: ListView.view ? ListView.view.width : 0
                height: isHeader ? Style.space(28) : Style.space(42)

                Text {
                  visible: rowRoot.isHeader
                  anchors.left: parent.left
                  anchors.leftMargin: Style.spacing.xs
                  anchors.verticalCenter: parent.verticalCenter
                  textFormat: Text.PlainText
                  text: rowRoot.isHeader ? String(rowRoot.modelData.label || "") : ""
                  color: root.mutedForeground
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.caption
                  font.capitalization: Font.AllUppercase
                  font.letterSpacing: 0.6
                }

                Rectangle {
                  visible: !rowRoot.isHeader
                  anchors.left: parent.left
                  anchors.right: parent.right
                  anchors.verticalCenter: parent.verticalCenter
                  height: Style.space(40)
                  radius: root.cornerRadius
                  color: rowRoot.isSelected ? root.selectedBackground
                    : (rowMouse.containsMouse ? Util.alpha(root.foreground, 0.04) : "transparent")

                  Text {
                    id: trailingText
                    anchors.right: parent.right
                    anchors.rightMargin: Style.spacing.controlPaddingX
                    anchors.verticalCenter: parent.verticalCenter
                    textFormat: Text.PlainText
                    text: rowRoot.isHeader ? "" : root.listRowTrailing(rowRoot.modelData)
                    color: rowRoot.modelData.current ? root.selectedText : root.mutedForeground
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.bodySmall
                  }

                  Text {
                    anchors.left: parent.left
                    anchors.leftMargin: Style.spacing.controlPaddingX
                    anchors.right: trailingText.left
                    anchors.rightMargin: Style.spacing.lg
                    anchors.verticalCenter: parent.verticalCenter
                    textFormat: Text.PlainText
                    text: rowRoot.isHeader ? "" : root.listRowTitle(rowRoot.modelData)
                    color: rowRoot.isSelected ? root.selectedText : root.foreground
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.body
                    elide: Text.ElideRight
                  }
                }

                MouseArea {
                  id: rowMouse
                  anchors.fill: parent
                  hoverEnabled: true
                  enabled: !rowRoot.isHeader
                  cursorShape: Qt.PointingHandCursor
                  onEntered: if (rowRoot.modelData.selectable) root.listIndex = rowRoot.index
                  onClicked: {
                    if (!rowRoot.modelData.selectable) return
                    root.listIndex = rowRoot.index
                    root.activateListRow()
                  }
                }
              }
            }

            Text {
              anchors.centerIn: parent
              visible: root.listRows.length === 0
              width: Math.min(parent.width - Style.space(40), Style.space(280))
              horizontalAlignment: Text.AlignHCenter
              textFormat: Text.PlainText
              text: root.listEmptyText()
              color: root.mutedForeground
              font.family: root.fontFamily
              font.pixelSize: Style.font.body
              wrapMode: Text.Wrap
            }
          }
        }
      }
    }

    // Arrow navigation for the sub-views. FilterInput forwards every key here
    // first; whatever this leaves unaccepted is typed into the filter.
    Item {
      id: listKeys
      Keys.onPressed: function(event) {
        if (event.key === Qt.Key_Up) {
          root.moveListSelection(-1)
          event.accepted = true
        } else if (event.key === Qt.Key_Down) {
          root.moveListSelection(1)
          event.accepted = true
        } else if (event.key === Qt.Key_PageUp) {
          root.moveListSelection(-8)
          event.accepted = true
        } else if (event.key === Qt.Key_PageDown) {
          root.moveListSelection(8)
          event.accepted = true
        } else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
          root.activateListRow()
          event.accepted = true
        }
      }
    }

    Shortcut {
      sequence: "Escape"
      enabled: root.opened
      onActivated: root.handleEscape()
    }
    Shortcut {
      sequence: "Ctrl+K"
      enabled: root.opened
      onActivated: root.openView("sessions")
    }
    Shortcut {
      sequence: "Ctrl+M"
      enabled: root.opened
      onActivated: root.openView("models")
    }
    Shortcut {
      sequence: "Ctrl+N"
      enabled: root.opened
      onActivated: root.openView("projects")
    }
  }

  onInputTextChanged: {
    if (chatInput.text !== root.inputText) chatInput.text = root.inputText
  }
}
