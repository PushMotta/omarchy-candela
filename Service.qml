import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Wayland
import Quickshell.Hyprland
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "Model.js" as Model
import "components"

// Headless singleton behind the Candela popup and studio. Owns the state
// cache (one `omarchy-candela state` call, shared), the hotplug listener,
// the pending-apply countdown, the identify badges, and the plugin's IPC
// target. Surfaces read `state` and call apply/keep/revert here so there is
// exactly one process talking to the backend at a time.
Item {
  id: root

  property var shell: null
  property var manifest: null
  property string omarchyPath: Quickshell.env("OMARCHY_PATH")

  readonly property string pluginId: manifest && manifest.id ? String(manifest.id) : "io.github.pushmotta.candela"
  readonly property string pluginDir: {
    var u = String(Qt.resolvedUrl("."))
    if (u.indexOf("file://") === 0) u = u.substring(7)
    return u.replace(/\/$/, "")
  }
  readonly property string cli: pluginDir + "/bin/omarchy-candela"

  // ------------------------------------------------------------ state
  property var state: null
  property bool loading: false
  property bool busy: writerRunning() || writerQueue.length > 0
  property string stateError: ""
  property string operationError: ""
  property string operationErrorAction: ""
  readonly property string lastError: operationError || stateError
  property string operationPhase: "idle"
  property var activeChange: null
  // A change this Service sent is summarised by its fields; one made from
  // the command line is known only by the displays the journal names.
  property string pendingSummary: activeChange ? Model.changeSummary(activeChange)
                                  : pending && Array.isArray(pending.targets) && pending.targets.length ? pending.targets.join(", ")
                                  : "Display settings"
  // What the confirmation bar shows once a change or a save has failed: the
  // backend's recovery record first, else the operation's own error.
  readonly property string recoveryError: state && state.recovery && state.recovery.error ? String(state.recovery.error) : operationError
  readonly property var displays: state && Array.isArray(state.displays) ? state.displays : []
  // Reduced motion follows Hyprland's own animations switch: turning the
  // compositor's motion off turns Candela's off with it.
  readonly property bool reducedMotion: state !== null && state.animations === false
  readonly property string focused: state ? String(state.focused || "") : ""
  // Hyprland's live focus, for choosing a screen right now; `focused` above
  // lags by one state refresh.
  readonly property string liveFocused: Hyprland.focusedMonitor && Hyprland.focusedMonitor.name ? String(Hyprland.focusedMonitor.name) : focused
  readonly property var pending: state && state.pending ? state.pending : null
  readonly property bool hasPending: pending !== null
  onHasPendingChanged: {
    if (hasPending) stripCursor = 1
    if (hasPending && operationPhase !== "failed" && operationPhase !== "saving" && operationPhase !== "reverting") operationPhase = "previewing"
    else if (!hasPending && operationPhase === "previewing") operationPhase = "idle"
  }
  readonly property int revertSeconds: state && state.revertSeconds ? Number(state.revertSeconds) : 15
  // A change kept at once (the workspace plan, a virtual display); while this
  // is set, `revert` undoes it.
  readonly property bool undoAvailable: !!(state && state.undo) && undoRemaining > 0
  readonly property string undoWhat: state && state.undo ? String(state.undo.what || "the last change") : ""
  // The backend forgets an undo after two minutes; count down here so the
  // button stops offering it on time, and refresh when it runs out.
  readonly property int undoRemaining: state && state.undo ? Math.max(0, Number(state.undo.remaining) - (now - Number(state.now || now))) : 0
  Timer {
    interval: 1000
    repeat: true
    running: !!(root.state && root.state.undo) && !root.hasPending
    onTriggered: { root.now = Math.floor(Date.now() / 1000); if (root.undoRemaining <= 0) root.scheduleRefresh() }
  }
  readonly property var virtualState: state && state.virtual ? state.virtual : ({ wayvnc: false, viewer: null, addresses: [], displays: {} })
  readonly property bool hasVirtual: Object.keys(virtualState.displays || {}).length > 0
  property int now: Math.floor(Date.now() / 1000)
  readonly property int pendingRemaining: hasPending ? Math.max(0, Number(pending.expires) - now) : 0

  signal stateChangedExternally()
  signal actionFinished(string action, bool ok, string output)
  signal requestFinished(int requestId, string action, bool ok, string output)
  property int nextRequestId: 1
  property var activeRequestIds: []

  function displayByName(name) {
    for (var i = 0; i < displays.length; i++) if (displays[i].name === name) return displays[i]
    return null
  }

  function refresh() {
    if (stateProc.running) { refreshQueued = true; return }
    loading = true
    stateProc.running = true
  }
  property bool refreshQueued: false

  function scheduleRefresh() { refreshTimer.restart() }

  Process {
    id: stateProc
    command: [root.cli, "state"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var parsed = Model.parseState(text)
        root.loading = false
        if (parsed) {
          root.state = parsed
          root.now = Math.floor(Date.now() / 1000)
          root.stateError = ""
          // The journal's phase is authoritative between this Service's own
          // operations: a failure recorded by the command line or the watchdog
          // must reach the bar too, and a journal cleared elsewhere ends it.
          if (!root.writerRunning())
            root.operationPhase = !parsed.pending ? "idle"
                                  : parsed.pending.phase === "failed" || root.operationPhase === "failed" ? "failed"
                                  : "previewing"
          root.stateChangedExternally()
          root.maybeRecover()
        } else {
          root.stateError = "omarchy-candela state returned no data"
        }
        if (root.refreshQueued) { root.refreshQueued = false; root.refresh() }
      }
    }
    stderr: StdioCollector {
      waitForEnd: true
      onStreamFinished: if (String(text).trim() !== "") console.warn("displays state:", String(text).trim())
    }
  }

  Timer {
    id: refreshTimer
    interval: 300
    repeat: false
    onTriggered: root.refresh()
  }

  // Tick the countdown while something is pending, then refresh once it
  // expires so the surfaces drop the bar even if the timer's notify was lost.
  Timer {
    interval: 1000
    repeat: true
    running: root.hasPending
    onTriggered: {
      root.now = Math.floor(Date.now() / 1000)
      if (root.pendingRemaining <= 0) root.scheduleRefresh()
    }
  }

  // ------------------------------------------------------------ actions
  //
  // apply() queues a FIFO of {change, immediately} requests behind whichever
  // one is currently running. A request queued behind one with the same
  // immediately flag merges into it (later field wins per display, per key;
  // null is a real value here too — it tells the backend to clear that
  // field, so it must overlay rather than be treated as absent) instead of
  // just replacing it, so unrelated fields queued mid-run (scale, then
  // rotation, then position) all reach the backend instead of only the
  // last one. A --now request never merges with a pending one: they always
  // run as separate, ordered process calls.
  property var writerQueue: []

  function writerRunning() { return applyProc.running || keepProc.running || revertProc.running }

  function pumpWriter() {
    if (writerRunning() || !writerQueue.length) return
    var q = writerQueue.slice(), next = q.shift(); writerQueue = q
    if (next.kind === "apply") { runApply(next); return }
    if (next.kind === "keep") { operationPhase = "saving"; keepProc.running = true; return }
    if (next.kind === "revert") { operationPhase = "reverting"; revertProc.running = true; return }
  }

  function apply(change, immediately) {
    var requestId = nextRequestId++
    var queue = writerQueue.slice()
    var tail = queue.length ? queue[queue.length - 1] : null
    if (tail && tail.kind === "apply" && tail.immediately === immediately)
      queue[queue.length - 1] = { kind: "apply", change: mergeApplyChange(tail.change, change), immediately: immediately, ids: tail.ids.concat([requestId]) }
    else
      queue.push({ kind: "apply", change: change, immediately: immediately, ids: [requestId] })
    writerQueue = queue
    pumpWriter()
    return requestId
  }

  // Overlay `incoming` onto `base` (both are apply() change objects: an
  // optional `displays` array of {name, ...fields} and an optional `global`
  // object). Matches displays by name, appending ones `base` didn't have.
  function mergeApplyChange(base, incoming) {
    var displays = (base.displays || []).map(function(d) {
      var copy = {}
      for (var k in d) copy[k] = d[k]
      return copy
    })
    var byName = {}
    for (var i = 0; i < displays.length; i++) byName[displays[i].name] = displays[i]
    var incomingDisplays = incoming.displays || []
    for (var j = 0; j < incomingDisplays.length; j++) {
      var nd = incomingDisplays[j]
      var existing = byName[nd.name]
      if (!existing) { existing = { name: nd.name }; displays.push(existing); byName[nd.name] = existing }
      for (var k2 in nd) existing[k2] = nd[k2]
    }
    // No displays key at all when neither side names one: a change without
    // it that only touches the plan is kept at once by the backend.
    var merged = displays.length ? { displays: displays } : {}
    // The plan arrives whole (every dropped entry already null), so the
    // later one replaces the earlier rather than merging into it.
    if (incoming.workspaces !== undefined) merged.workspaces = incoming.workspaces
    else if (base.workspaces !== undefined) merged.workspaces = base.workspaces
    if (base.global || incoming.global) {
      var g = {}
      for (var gk in base.global) g[gk] = base.global[gk]
      for (var gk2 in incoming.global) g[gk2] = incoming.global[gk2]
      merged.global = g
    }
    return merged
  }

  function runApply(next) {
    var args = [root.cli, "apply"]
    if (next.immediately) args.push("--now")
    args.push(JSON.stringify(next.change))
    applyProc.command = args
    activeChange = next.change
    activeRequestIds = next.ids || []
    operationPhase = "applying"
    applyProc.running = true
  }

  function applyDisplay(name, fields, immediately) {
    var d = {}
    for (var k in fields) d[k] = fields[k]
    d.name = name
    apply({ displays: [d] }, immediately)
  }

  function keep() {
    cancelQueuedPreviews()
    if (applyProc.running) { decisionAfterApply = "keep"; return }
    enqueueDecision("keep")
  }

  function revert() {
    cancelQueuedPreviews()
    if (applyProc.running) { decisionAfterApply = "revert"; return }
    enqueueDecision("revert")
  }
  property string decisionAfterApply: ""

  function enqueueDecision(kind) {
    // The latest explicit choice wins until the decision starts.
    var q = writerQueue.filter(function(x) { return x.kind !== "keep" && x.kind !== "revert" })
    q.push({ kind: kind }); writerQueue = q; pumpWriter()
  }

  function cancelQueuedPreviews() {
    var queued = [], retained = []
    for (var qi = 0; qi < writerQueue.length; qi++) {
      if (writerQueue[qi].kind === "apply" || writerQueue[qi].preview === true) queued.push(writerQueue[qi])
      else retained.push(writerQueue[qi])
    }
    writerQueue = retained
    for (var i = 0; i < queued.length; i++) {
      var ids = queued[i].ids || []
      for (var j = 0; j < ids.length; j++) requestFinished(ids[j], "apply", false, "Cancelled by Keep/Revert")
    }
  }

  function failOperation(action, message) {
    operationErrorAction = action
    operationError = message
    operationPhase = "failed"
  }
  function succeedOperation(action) {
    if (operationErrorAction === action) { operationError = ""; operationErrorAction = "" }
  }
  function acknowledgeError() {
    operationError = ""; operationErrorAction = ""
    if (operationPhase === "failed") operationPhase = hasPending ? "previewing" : "idle"
  }


  function sendWorkspacesHome() {
    if (workspacesHomeProc.running) return
    workspacesHomeProc.running = true
  }

  Process {
    id: workspacesHomeProc
    command: [root.cli, "workspaces", "home"]
    property int lastExitCode: -1
    stdout: StdioCollector { waitForEnd: true }
    stderr: StdioCollector { id: workspacesHomeErr; waitForEnd: true }
    onExited: function(exitCode) { workspacesHomeProc.lastExitCode = exitCode }
    onRunningChanged: {
      if (running) return
      if (workspacesHomeProc.lastExitCode !== 0) root.failOperation("workspaces", String(workspacesHomeErr.text || "").trim() || "Could not move the workspaces home")
      else root.succeedOperation("workspaces")
      root.refresh()
    }
  }

  function setColourMode(name, mode) {
    var d = displayByName(name)
    if (!d) return
    applyDisplay(name, Model.fieldsForMode(mode, d.capabilities, Model.effectiveIntent(d)), false)
  }

  function setSdrWhite(name, nits) {
    // The backend joins --now into an existing preview. Avoiding --now here
    // also makes the intent explicit and keeps confirmation visible.
    applyDisplay(name, { sdr_max_luminance: Math.round(nits) }, hasPending ? false : true)
  }

  function setBrightness(name, percent) {
    if (!name) return
    brightnessProc.command = [root.cli, "brightness", name, Math.round(percent) + "%"]
    if (brightnessProc.running) { brightnessQueued = brightnessProc.command; return }
    brightnessProc.running = true
  }
  property var brightnessQueued: null

  // All three below: success is the exit code, not "did it write to
  // stderr" — the backend can warn on stderr and still exit 0 (e.g. an
  // EDID that doesn't advertise HDR), and die() can exit non-zero with
  // useful stdout already flushed. exited() and the stdio collectors'
  // streamFinished have no guaranteed order (see wifiqr/Panel.qml's
  // pwProc upstream for the same caveat), so the exit code is stashed in
  // onExited and only read once onRunningChanged fires — running is held
  // true until both collectors (waitForEnd: true) have finished, so by
  // then the exit code and the text are both settled.
  Process {
    id: applyProc
    property int lastExitCode: -1
    stdout: StdioCollector { id: applyOut; waitForEnd: true }
    stderr: StdioCollector { id: applyErr; waitForEnd: true }
    onExited: function(exitCode) { applyProc.lastExitCode = exitCode }
    onRunningChanged: {
      if (running) return
      var ok = applyProc.lastExitCode === 0
      var out = ok ? String(applyOut.text || "").trim() : String(applyErr.text || "").trim()
      if (!ok) root.failOperation("apply", out || "Could not apply display settings")
      else { root.succeedOperation("apply"); root.operationPhase = "checking" }
      root.actionFinished("apply", ok, out)
      for (var i = 0; i < root.activeRequestIds.length; i++) root.requestFinished(root.activeRequestIds[i], "apply", ok, out)
      root.activeRequestIds = []
      if (root.decisionAfterApply !== "") {
        var decision = root.decisionAfterApply; root.decisionAfterApply = ""
        if (decision === "revert" || ok) root.enqueueDecision(decision)
      }
      root.refresh()
      root.pumpWriter()
    }
  }

  Process {
    id: keepProc
    command: [root.cli, "keep"]
    property int lastExitCode: -1
    stdout: StdioCollector { id: keepOut; waitForEnd: true }
    stderr: StdioCollector { id: keepErr; waitForEnd: true }
    onExited: function(exitCode) { keepProc.lastExitCode = exitCode }
    onRunningChanged: {
      if (running) return
      var ok = keepProc.lastExitCode === 0
      var out = ok ? String(keepOut.text || "").trim() : String(keepErr.text || "").trim()
      if (!ok) root.failOperation("keep", out || "Could not save display settings")
      else { root.succeedOperation("keep"); root.operationPhase = "idle"; root.activeChange = null }
      root.actionFinished("keep", ok, out)
      root.refresh()
      root.pumpWriter()
    }
  }

  Process {
    id: revertProc
    command: [root.cli, "revert"]
    property int lastExitCode: -1
    stdout: StdioCollector { id: revertOut; waitForEnd: true }
    stderr: StdioCollector { id: revertErr; waitForEnd: true }
    onExited: function(exitCode) { revertProc.lastExitCode = exitCode }
    onRunningChanged: {
      if (running) return
      var ok = revertProc.lastExitCode === 0
      var out = ok ? String(revertOut.text || "").trim() : String(revertErr.text || "").trim()
      if (!ok) root.failOperation("revert", out || "Could not restore display settings")
      else { root.succeedOperation("revert"); root.operationPhase = "idle"; root.activeChange = null }
      root.actionFinished("revert", ok, out)
      root.refresh()
      root.pumpWriter()
    }
  }

  Process {
    id: brightnessProc
    property int lastExitCode: -1
    stdout: StdioCollector { id: brightnessOut; waitForEnd: true }
    stderr: StdioCollector { id: brightnessErr; waitForEnd: true }
    onExited: function(exitCode) { brightnessProc.lastExitCode = exitCode }
    onRunningChanged: {
      if (running) return
      var ok = brightnessProc.lastExitCode === 0
      var out = ok ? String(brightnessOut.text || "").trim() : String(brightnessErr.text || "").trim()
      if (!ok) root.failOperation("brightness", out || "The display did not accept the brightness change")
      else root.succeedOperation("brightness")
      root.actionFinished("brightness", ok, out)
      if (root.brightnessQueued) { var next = root.brightnessQueued; root.brightnessQueued = null; brightnessProc.command = next; brightnessProc.running = true }
      else root.refresh()
    }
  }

  // ------------------------------------------------------------ hotplug
  //
  // Hyprland's event socket tells us when displays come and go and when the
  // config reloaded (which is how keep/revert land). One socat per session.
  readonly property string hyprSocket: {
    var runtime = Quickshell.env("XDG_RUNTIME_DIR") || ""
    var sig = Quickshell.env("HYPRLAND_INSTANCE_SIGNATURE") || ""
    return runtime && sig ? runtime + "/hypr/" + sig + "/.socket2.sock" : ""
  }

  Process {
    id: eventProc
    command: ["socat", "-U", "-", "UNIX-CONNECT:" + root.hyprSocket]
    running: root.hyprSocket !== ""
    stdout: SplitParser {
      onRead: function(line) {
        var l = String(line || "")
        if (l.indexOf("monitoradded") === 0 || l.indexOf("monitorremoved") === 0 || l.indexOf("configreloaded") === 0 || l.indexOf("focusedmon") === 0)
          root.scheduleRefresh()
        // A display plugged in may be one whose kept rule the layout lacks.
        if (l.indexOf("monitoradded>>") === 0) reconcileTimer.restart()
        // Hyprland parks an unplugged display's workspaces on the first other
        // display, which can be a virtual one nobody can see.
        if (l.indexOf("monitorremoved>>") === 0 && root.hasVirtual) guardTimer.restart()
      }
    }
    onRunningChanged: if (!running && root.hyprSocket !== "") eventRestart.restart()
  }

  Timer {
    id: eventRestart
    interval: 2000
    repeat: false
    onTriggered: if (!eventProc.running) eventProc.running = true
  }

  // The backend rewrites pending.json on every apply/keep/revert, including
  // the detached revert timer, so watching it keeps the surfaces truthful.
  FileView {
    path: (root.state && root.state.paths && root.state.paths.stateDir
           ? String(root.state.paths.stateDir)
           : ((Quickshell.env("XDG_STATE_HOME") || (Quickshell.env("HOME") + "/.local/state")) + "/omarchy/candela")) + "/pending.json"
    watchChanges: true
    printErrors: false
    onFileChanged: root.scheduleRefresh()
    onLoadFailed: root.scheduleRefresh()
  }

  // ------------------------------------------------------------ recovery
  //
  // Every display off means nowhere to draw a Keep button and, straight after
  // boot, a black screen: a kept layout that switches a display off is
  // unconditional, so booting it without the other display attached leaves
  // nothing lit. The backend switches the built-in (or first) display back
  // on; this only notices. One attempt per dark spell, so a rescue the
  // compositor refuses cannot loop.
  property bool recoverAttempted: false

  function maybeRecover() {
    // A virtual display that is on is still nothing anyone can see.
    var real = displays.filter(function(d) { return !d.virtual })
    if (!real.length) return
    for (var i = 0; i < real.length; i++) if (real[i].enabled) { recoverAttempted = false; return }
    if (recoverAttempted || recoverProc.running) return
    recoverAttempted = true
    recoverProc.running = true
  }

  Process {
    id: recoverProc
    command: [root.cli, "recover"]
    stdout: StdioCollector { waitForEnd: true }
    stderr: StdioCollector {
      waitForEnd: true
      onStreamFinished: if (String(text).trim() !== "") root.operationError = String(text).trim()
    }
    onRunningChanged: if (!running) root.refresh()
  }

  // ------------------------------------------------------------ surfaces
  //
  // Which screens already show a Keep/Revert control of their own: the
  // studio (one window, on the screen it opened on) and any open popup (one
  // per bar). The every-screen strip below stays off those screens, and only
  // takes the keyboard while none of them is open. Surfaces bump the epoch
  // whenever they open or close; reading it inside these is what makes the
  // bindings re-run.
  property string studioScreen: ""
  property int surfaceEpoch: 0

  function surfacesChanged() { surfaceEpoch++ }

  function screenHasSurface(name) {
    if (surfaceEpoch < 0) return false
    if (studioScreen !== "" && studioScreen === name) return true
    for (var i = 0; i < popups.length; i++) if (popups[i].opened && popups[i].screenName === name) return true
    return false
  }

  readonly property bool anySurfaceOpen: {
    if (surfaceEpoch < 0) return false
    if (studioScreen !== "") return true
    for (var i = 0; i < popups.length; i++) if (popups[i].opened) return true
    return false
  }

  // The strip that gets the keyboard: the one on the focused screen, else the
  // first screen that has one.
  readonly property string keyboardScreen: {
    if (surfaceEpoch < 0) return ""
    var names = []
    for (var i = 0; i < Quickshell.screens.length; i++) {
      var n = String(Quickshell.screens[i].name)
      if (!screenHasSurface(n)) names.push(n)
    }
    if (names.indexOf(liveFocused) !== -1) return liveFocused
    return names.length ? names[0] : ""
  }

  // ------------------------------------------------------------ pending strip
  //
  // A Keep/Revert control on every screen while a change is pending, except
  // the screens whose studio or popup already shows one. It is owned here,
  // not by a surface, so it survives the surface losing its screen to the
  // very change it applied, and it exists at all for a change made from the
  // command line. While no surface is open the strip on the focused screen
  // has the keyboard: ↵ acts on the highlighted button (Keep by default),
  // esc reverts, h/l move between the two. Same keys as the studio's bar.
  property int stripCursor: 1
  function handleStripKey(event) {
    var k = event.key
    if (k === Qt.Key_Return || k === Qt.Key_Enter || k === Qt.Key_Space) { if (stripCursor === 0) revert(); else keep(); return true }
    if (k === Qt.Key_Y) { keep(); return true }
    if (k === Qt.Key_Escape || k === Qt.Key_N || k === Qt.Key_R) { revert(); return true }
    if (k === Qt.Key_H || k === Qt.Key_Left) { stripCursor = 0; return true }
    if (k === Qt.Key_L || k === Qt.Key_Right) { stripCursor = 1; return true }
    return false
  }

  Variants {
    model: root.hasPending ? Quickshell.screens : []

    PanelWindow {
      id: stripWindow
      required property var modelData
      readonly property string screenName: modelData ? String(modelData.name) : ""
      readonly property bool shown: root.hasPending && !root.screenHasSurface(screenName)
      readonly property bool ownsKeyboard: shown && !root.anySurfaceOpen && root.keyboardScreen === screenName

      screen: modelData
      visible: shown
      color: "transparent"
      exclusionMode: ExclusionMode.Ignore
      WlrLayershell.namespace: "omarchy-candela-pending"
      WlrLayershell.layer: WlrLayer.Overlay
      WlrLayershell.keyboardFocus: ownsKeyboard ? WlrKeyboardFocus.Exclusive : WlrKeyboardFocus.None
      anchors { top: true; left: true; right: true }
      margins.top: Style.bar.sizeHorizontal + Style.gapsOut * 2
      implicitHeight: stripCard.implicitHeight + Style.gapsOut * 2
      // Only the card takes input; the rest of the band lets clicks through.
      mask: Region { item: stripCard }

      onOwnsKeyboardChanged: if (ownsKeyboard) Qt.callLater(function() { stripKeys.forceActiveFocus() })

      BorderSurface {
        id: stripCard
        anchors.horizontalCenter: parent.horizontalCenter
        anchors.top: parent.top
        width: Math.min(Style.space(600), stripWindow.width - Style.gapsOut * 4)
        implicitHeight: stripColumn.implicitHeight + contentTopInset + contentBottomInset
        color: Commons.Color.popups.background
        radius: Style.cornerRadius
        borderSpec: Border.surfaceSpec("popups", "border", Commons.Color.popups.border, Math.max(1, Style.space(2)))
        padding: Style.spacing.panelPadding

        FocusScope {
          id: stripKeys
          anchors.fill: parent
          anchors.topMargin: stripCard.contentTopInset
          anchors.rightMargin: stripCard.contentRightInset
          anchors.bottomMargin: stripCard.contentBottomInset
          anchors.leftMargin: stripCard.contentLeftInset
          focus: stripWindow.ownsKeyboard
          Keys.onPressed: function(event) { if (root.handleStripKey(event)) event.accepted = true }

          Column {
            id: stripColumn
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.top: parent.top
            spacing: Style.spacing.xs

            ApplyBar {
              width: parent.width
              bare: true
              remaining: root.pendingRemaining
              total: root.revertSeconds
              foreground: Commons.Color.popups.text
              fontFamily: Style.font.family
              cursorIndex: stripWindow.ownsKeyboard ? root.stripCursor : -1
              summary: root.pendingSummary
              phase: root.operationPhase
              error: root.recoveryError
              reducedMotion: root.reducedMotion
              onKeep: root.keep()
              onRevert: root.revert()
              onHovered: function(index, h) { if (h) root.stripCursor = index }
            }

            Text {
              visible: stripWindow.ownsKeyboard
              textFormat: Text.PlainText
              text: "↵ keep · esc revert · h/l choose"
              color: Qt.darker(Commons.Color.popups.text, 1.4)
              font.family: Style.font.family
              font.pixelSize: Style.font.caption
            }
          }
        }
      }
    }
  }

  // ------------------------------------------------------------ popups
  //
  // One Popup instance lives in every bar (one bar per screen). They register
  // here so a keybinding can toggle the one on the focused display.
  property var popups: []

  function registerPopup(p) {
    var next = popups.slice()
    if (next.indexOf(p) === -1) next.push(p)
    popups = next
  }

  function unregisterPopup(p) {
    popups = popups.filter(function(x) { return x !== p })
  }

  function togglePopup() {
    if (!popups.length) return false
    var target = null
    for (var i = 0; i < popups.length; i++) {
      var p = popups[i]
      if (p.opened) { p.close(); return true }
      if (p.screenName === root.liveFocused) target = p
    }
    (target || popups[0]).open()
    return true
  }

  // ------------------------------------------------------------ identify
  //
  // Two flags, because one cannot both hold the windows open and drive the
  // animation: `identifying` owns the surfaces, `identifyShown` is what the
  // badges animate towards. Binding opacity to a flag that is already true
  // when the window is built starts it at 1 and skips the entrance entirely,
  // so the badges animate themselves on completion instead.
  property bool identifying: false
  property bool identifyShown: false

  function identify() {
    identifying = true
    identifyShown = true
    identifyTimer.restart()
  }

  Timer {
    id: identifyTimer
    interval: 2000
    repeat: false
    onTriggered: { root.identifyShown = false; identifyHideTimer.restart() }
  }

  Timer {
    id: identifyHideTimer
    interval: 220
    repeat: false
    onTriggered: root.identifying = false
  }

  Variants {
    model: root.identifying ? Quickshell.screens : []

    PanelWindow {
      id: badgeWindow
      required property var modelData
      readonly property var display: root.displayByName(modelData.name)

      screen: modelData
      anchors { top: true; bottom: true; left: true; right: true }
      color: "transparent"
      exclusionMode: ExclusionMode.Ignore
      WlrLayershell.namespace: "omarchy-candela-identify"
      WlrLayershell.layer: WlrLayer.Overlay
      WlrLayershell.keyboardFocus: WlrKeyboardFocus.None
      mask: Region {}

      // One screen lights up at a time, 60 ms apart, so a glance across the
      // desk reads as a sequence rather than a flash. The accent frame is the
      // part you see from the far end of the room; the card carries the name.
      Item {
        id: overlay
        anchors.fill: parent
        opacity: 0

        readonly property int screenIndex: {
          var list = Quickshell.screens
          for (var i = 0; i < list.length; i++)
            if (list[i] && list[i].name === badgeWindow.modelData.name) return i
          return 0
        }

        Component.onCompleted: showAnim.restart()

        Connections {
          target: root
          function onIdentifyShownChanged() {
            if (root.identifyShown) showAnim.restart()
            else { showAnim.stop(); hideAnim.restart() }
          }
        }

        SequentialAnimation {
          id: showAnim
          PauseAnimation { duration: root.reducedMotion ? 0 : overlay.screenIndex * 60 }
          ParallelAnimation {
            NumberAnimation { target: overlay; property: "opacity"; to: 1; duration: root.reducedMotion ? 0 : 160; easing.type: Easing.OutCubic }
            NumberAnimation { target: badge; property: "scale"; to: 1; duration: root.reducedMotion ? 0 : 200; easing.type: Easing.OutCubic }
          }
        }

        NumberAnimation {
          id: hideAnim
          target: overlay
          property: "opacity"
          to: 0
          duration: root.reducedMotion ? 0 : 180
          easing.type: Easing.OutCubic
        }

        BorderSurface {
          anchors.fill: parent
          color: "transparent"
          radius: Style.cornerRadius
          borderSpec: Border.flat(Commons.Color.accent, Math.max(2, Style.space(3)))
        }

        BorderSurface {
          id: badge
          anchors.centerIn: parent
          width: badgeColumn.implicitWidth + Style.space(44)
          height: badgeColumn.implicitHeight + Style.space(36)
          color: Commons.Color.popups.background
          radius: Style.cornerRadius
          borderSpec: Border.surfaceSpec("popups", "border", Commons.Color.popups.border, Math.max(1, Style.space(2)))
          scale: 0.96

          Column {
            id: badgeColumn
            anchors.centerIn: parent
            spacing: Style.space(4)

            Text {
              textFormat: Text.PlainText
              text: badgeWindow.modelData.name
              color: Commons.Color.popups.text
              font.family: Style.font.family
              font.pixelSize: Style.font.displayLarge
              font.bold: true
            }

            Text {
              textFormat: Text.PlainText
              text: {
                var d = badgeWindow.display
                if (!d) return ""
                var parts = []
                if (d.model) parts.push(String(d.model).trim())
                parts.push(d.x + ", " + d.y)
                parts.push(Model.metaLine(d).split(" · ").slice(0, 1).join(""))
                var mode = Model.colourMode(d)
                parts.push(mode === "hdr" ? "HDR" : (mode === "wide" ? "Wide" : "SDR"))
                return parts.join(" · ")
              }
              color: Qt.darker(Commons.Color.popups.text, 1.4)
              font.family: Style.font.family
              font.pixelSize: Style.font.caption
              font.bold: true
            }
          }
        }
      }
    }
  }

  // ------------------------------------------------------------ IPC
  IpcHandler {
    target: root.pluginId

    function refresh(): void { root.refresh() }
    function identify(): void { root.identify() }
    function state(): string { return root.state ? JSON.stringify(root.state) : "{}" }
    function recover(): void { root.recoverAttempted = false; root.maybeRecover() }
    // `omarchy-candela virtual view NAME window on|off` lands here.
    function preview(name: string, on: string): string {
      if (on === "on" && !root.screenNamed(name)) return "no display named " + name
      root.setPreview(name, on === "on")
      return "ok"
    }
    function keep(): void { root.keep() }
    function revert(): void { root.revert() }
    function open(): void { if (root.shell) root.shell.summon(root.pluginId, "{}") }
    function popup(): string { return root.togglePopup() ? "ok" : "no popup" }
    function hdr(mode: string, display: string): string {
      var name = display && display !== "" ? display : root.focused
      var m = mode === "on" ? "hdr" : (mode === "wide" ? "wide" : "sdr")
      root.setColourMode(name, m)
      return "ok"
    }
  }

  // ------------------------------------------------------------ virtual displays
  //
  // They live only as long as Hyprland does, so each shell start recreates
  // the kept ones. Every other virtual action is a command, run one at a
  // time; the result reaches the surfaces through a refresh.
  property var virtualQueue: []
  property string virtualSecretFor: ""
  property var virtualSecret: null
  signal virtualFinished(string action, bool ok, string output)

  function runVirtual(args) {
    var q = virtualQueue.slice(); q.push(args); virtualQueue = q
    pumpVirtual()
  }
  function pumpVirtual() {
    if (virtualProc.running || !virtualQueue.length) return
    var q = virtualQueue.slice(), next = q.shift(); virtualQueue = q
    virtualProc.command = [root.cli, "virtual"].concat(next)
    virtualProc.running = true
  }
  function virtualAdd(use) { runVirtual(["add", use]) }
  function virtualRemove(name) { runVirtual(["remove", name]) }
  function virtualView(name, kind, on, extra) { runVirtual(["view", name, kind, on ? "on" : "off"].concat(extra || [])) }
  function virtualGather(name) { runVirtual(["gather", name]) }
  // Nobody is viewing it through Candela: its window is closed and no
  // network viewer is connected. A call sharing it cannot be seen from here.
  function virtualUnseen(name) {
    var info = (virtualState.displays || {})[name] || {}
    var clients = (info.network && info.network.clients) || []
    return previews.indexOf(name) === -1 && clients.length === 0
  }
  function virtualDisconnect(name, id) { runVirtual(["disconnect", name, String(id)]) }
  function installWayvnc() { runVirtual(["install"]) }

  // ------------------------------------------------------------ previews
  //
  // The window view of a virtual display is drawn here: Quickshell's own
  // live capture of that screen, in a floating window. Nothing to install,
  // nothing on a socket or the network, and watch-only: to work on a
  // virtual display, place it beside the desk and move the pointer there.
  property var previews: []

  function setPreview(name, on) {
    var list = previews.filter(function(n) { return n !== name })
    if (on) {
      if (!screenNamed(name)) return
      // A window opens on the display that has focus; on the virtual display
      // itself it would be capturing its own picture.
      var f = Hyprland.focusedMonitor ? String(Hyprland.focusedMonitor.name) : ""
      if (/^VIRTUAL-[0-9]+$/.test(f)) focusRealDisplay()
      list.push(name)
    }
    previews = list
  }
  function togglePreview(name) { setPreview(name, previews.indexOf(name) === -1) }

  function screenNamed(name) {
    for (var i = 0; i < Quickshell.screens.length; i++) if (String(Quickshell.screens[i].name) === name) return Quickshell.screens[i]
    return null
  }

  function focusRealDisplay() {
    var real = displays.filter(function(d) { return !d.virtual && d.enabled }).sort(function(a, b) { return a.x - b.x })
    if (!real.length) return
    focusProc.command = ["hyprctl", "dispatch", "hl.dsp.focus({ monitor = \"" + real[0].name + "\" })"]
    focusProc.running = true
  }
  Process { id: focusProc }

  // A display that went away takes its window with it.
  Connections {
    target: Quickshell
    function onScreensChanged() {
      var kept = root.previews.filter(function(n) { return root.screenNamed(n) !== null })
      if (kept.length !== root.previews.length) root.previews = kept
    }
  }

  Variants {
    model: root.previews
    FloatingWindow {
      id: previewWindow
      required property var modelData
      readonly property var source: root.screenNamed(modelData)
      readonly property var info: (root.virtualState.displays || {})[modelData] || ({})
      title: "Candela · " + modelData + (info.label ? " · " + info.label : "")
      implicitWidth: 960
      implicitHeight: 540
      color: "black"
      ScreencopyView {
        id: previewView
        anchors.fill: parent
        live: true
        paintCursor: true
        captureSource: previewWindow.source
      }
      Text {
        anchors.centerIn: parent
        visible: !previewView.hasContent
        textFormat: Text.PlainText
        text: previewWindow.source ? "Waiting for " + previewWindow.modelData + "…" : previewWindow.modelData + " is not there"
        color: "#9a9a9a"
        font.family: Style.font.family
        font.pixelSize: Style.font.body
      }
      onClosed: root.setPreview(modelData, false)
    }
  }
  function hideVirtualSecret() { virtualSecretFor = ""; virtualSecret = null }
  function showVirtualSecret(name) {
    if (virtualSecretFor === name && virtualSecret) { virtualSecretFor = ""; virtualSecret = null; return }
    secretProc.command = [root.cli, "virtual", "secret", name, "--qr"]
    virtualSecretFor = name
    virtualSecret = null
    secretProc.running = true
  }
  // A new password, shown at once: the server restarts with it, so anyone
  // viewing is disconnected and has to log in again.
  function newVirtualSecret(name) {
    if (secretProc.running) return
    secretProc.command = [root.cli, "virtual", "secret", name, "--new", "--qr"]
    virtualSecretFor = name
    virtualSecret = null
    secretProc.running = true
  }

  Process {
    id: virtualProc
    property int lastExitCode: -1
    stdout: StdioCollector { id: virtualOut; waitForEnd: true }
    stderr: StdioCollector { id: virtualErr; waitForEnd: true }
    onExited: function(exitCode) { virtualProc.lastExitCode = exitCode }
    onRunningChanged: {
      if (running) return
      var ok = virtualProc.lastExitCode === 0
      var out = ok ? String(virtualOut.text || "").trim() : String(virtualErr.text || "").trim()
      var action = virtualProc.command.length > 2 ? String(virtualProc.command[2]) : "virtual"
      if (!ok) root.failOperation("virtual", out || "The virtual display command failed")
      else root.succeedOperation("virtual")
      root.virtualFinished(action, ok, out)
      root.refresh()
      root.pumpVirtual()
    }
  }

  // The password is read on demand and forgotten when the studio closes or it
  // is hidden again; it is never part of the state.
  Process {
    id: secretProc
    onRunningChanged: if (!running) root.refresh()
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        try { root.virtualSecret = JSON.parse(String(text || "")) } catch (e) { root.virtualSecret = null }
      }
    }
  }

  Process {
    id: restoreProc
    command: [root.cli, "virtual", "restore"]
    onRunningChanged: if (!running) { root.refresh(); reconcileTimer.restart() }
  }
  // Brings the kept layout up to date with the displays plugged in: rules
  // written by Candela 1.3.0 named ports, not displays, and a display back on
  // its port may need its rule written again. It touches nothing otherwise.
  // Once at start, after the virtual displays are back, and after a plug-in.
  Process {
    id: reconcileProc
    command: [root.cli, "reconcile"]
    onRunningChanged: if (!running) root.refresh()
  }
  Timer {
    id: reconcileTimer
    interval: 800
    onTriggered: if (!reconcileProc.running) reconcileProc.running = true; else restart()
  }
  Process {
    id: guardProc
    command: [root.cli, "virtual", "guard"]
    onRunningChanged: if (!running) root.refresh()
  }
  Timer {
    id: guardTimer
    interval: 400
    onTriggered: if (!guardProc.running) guardProc.running = true
  }
  // Give Hyprland a moment after the shell starts before asking it for outputs.
  Timer {
    interval: 1500
    running: true
    onTriggered: if (!restoreProc.running) restoreProc.running = true
  }

  Component.onCompleted: refresh()
}
