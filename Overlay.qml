import Quickshell
import Quickshell.Io
import Quickshell.Wayland
import QtQuick
import qs.Commons
import qs.Ui

Item {
  id: root

  property var shell: null
  property var manifest: null
  property bool opened: false

  // Shares the [menu] surface tokens so themes that style the menu style this.
  property color background: Color.menu.background
  property color foreground: Color.menu.text
  readonly property color dim: Qt.darker(foreground, 1.5)
  property color border: Color.menu.border
  property var borderSpec: Border.surfaceSpec("menu", "border", border, Math.max(1, Style.space(2)))
  property color scrim: Color.menu.scrim
  property color selectedBackground: Color.menu.selectedBackground
  property color selectedText: Color.menu.selectedText
  readonly property int cornerRadius: Style.cornerRadius
  property string fontFamily: Style.font.menuFamily
  property int contentMargin: Style.spacing.panelPadding
  property int cardWidth: Math.min(Style.space(880), panel.width - Style.gapsOut * 2)
  property int cardHeight: Math.min(Style.space(600), panel.height - Style.gapsOut * 2)
  property int listWidth: Style.space(260)

  readonly property string scriptsDir: decodeURIComponent(Qt.resolvedUrl("scripts/").toString()).replace("file://", "")
  readonly property string configDir: Quickshell.env("HOME") + "/.config/omatidy"
  readonly property string rulesPath: configDir + "/rules.json"
  readonly property string watchMarker: configDir + "/watching"
  readonly property string logPath: (Quickshell.env("XDG_STATE_HOME") || (Quickshell.env("HOME") + "/.local/state")) + "/omatidy/omatidy.log"

  property var rules: []
  property string editingId: ""      // "" shows activity in the right pane
  readonly property int editingIndex: indexOf(editingId)
  readonly property var editingRule: editingIndex >= 0 ? rules[editingIndex] : null

  property var resultLines: []
  property string resultTitle: ""
  property var activity: []

  // The watcher marker file makes the choice survive shell restarts; the
  // engine process below is bound to this property.
  property bool watching: false

  readonly property var conditionTypes: [
    { value: "nameContains", label: "Name contains" },
    { value: "nameGlob", label: "Name matches glob" },
    { value: "extension", label: "Extension is" },
    { value: "contentContains", label: "Content contains" },
    { value: "olderThanDays", label: "Older than (days)" },
    { value: "sizeOverMb", label: "Larger than (MB)" },
    { value: "sizeUnderMb", label: "Smaller than (MB)" }
  ]
  readonly property var actionTypes: [
    { value: "move", label: "Move to folder" },
    { value: "copy", label: "Copy to folder" },
    { value: "rename", label: "Rename" },
    { value: "extract", label: "Extract archive" },
    { value: "trash", label: "Move to trash" },
    { value: "delete", label: "Delete permanently" }
  ]

  function conditionHint(type) {
    if (type === "nameContains") return "invoice"
    if (type === "nameGlob") return "*.iso"
    if (type === "extension") return "pdf, docx"
    if (type === "contentContains") return "invoice (text & PDF)"
    if (type === "olderThanDays") return "7"
    if (type === "sizeOverMb") return "500"
    return "1"
  }

  function indexOf(id) {
    for (var i = 0; i < rules.length; i++) if (rules[i].id === id) return i
    return -1
  }

  function prettyPath(path) {
    var home = Quickshell.env("HOME")
    return path && path.indexOf(home) === 0 ? "~" + path.substring(home.length) : (path || "")
  }

  // ---------- overlay contract ----------

  function open(payloadJson) {
    root.opened = true
    root.resultLines = []
    root.reloadRules()
    logTailProc.running = true
    Qt.callLater(function() { keyCatcher.forceActiveFocus() })
  }

  function close() {
    root.opened = false
  }

  function dismiss() {
    root.opened = false
    if (root.shell && typeof root.shell.hide === "function")
      root.shell.hide((root.manifest && root.manifest.id) || "bottelet.omatidy")
  }

  function toggle() {
    if (root.opened) root.dismiss()
    else root.open("{}")
  }

  function selectStep(step) {
    if (rules.length === 0) return
    var at = editingIndex
    var next = at === -1 ? (step > 0 ? 0 : rules.length - 1)
                         : Math.min(rules.length - 1, Math.max(0, at + step))
    root.resultLines = []
    root.editingId = rules[next].id
  }

  // ---------- rules persistence ----------

  property string pendingSave: ""

  // Edits are refused until the first load settles: saving before the file
  // has been read would clobber rules written by the app or by hand.
  property bool rulesLoaded: false

  function saveRules(next) {
    if (!rulesLoaded) return
    root.rules = next
    root.pendingSave = JSON.stringify({ rules: next }, null, 2)
    saveProc.stdinEnabled = true
    saveProc.running = true
  }

  function patchRule(index, patch) {
    var next = rules.slice()
    var rule = JSON.parse(JSON.stringify(next[index]))
    for (var key in patch) rule[key] = patch[key]
    next[index] = rule
    saveRules(next)
  }

  function addRule() {
    var id = "r" + Date.now()
    var next = rules.slice()
    next.push({ id: id, name: "New rule", enabled: true, folder: "~/Downloads",
                matchAll: true, conditions: [], actions: [] })
    saveRules(next)
    editingId = id
  }

  function removeRule(index) {
    var next = rules.slice()
    next.splice(index, 1)
    saveRules(next)
    if (editingIndex === -1) editingId = ""
  }

  function patchList(index, key, itemIndex, itemPatch) { // itemPatch null = remove
    var list = JSON.parse(JSON.stringify(rules[index][key] || []))
    if (itemPatch === null) list.splice(itemIndex, 1)
    else if (itemIndex >= list.length) list.push(itemPatch)
    else for (var k in itemPatch) list[itemIndex][k] = itemPatch[k]
    var patch = {}
    patch[key] = list
    patchRule(index, patch)
  }

  // The save payload goes over stdin: argv strings cap out silently at
  // MAX_ARG_STRLEN (~128 KiB), and the rules file is exactly the kind of
  // thing that grows.
  Process {
    id: saveProc
    command: ["bash", "-c",
      'mkdir -p "$(dirname "$1")" && jq . > "$1.tmp" && mv "$1.tmp" "$1"',
      "omatidy-save", root.rulesPath]
    onStarted: {
      write(root.pendingSave)
      root.pendingSave = ""
      stdinEnabled = false  // close stdin so jq sees EOF
    }
    onExited: root.reloadRules()
  }

  // rules.json is locally writable and this overlay is keep-loaded, so never
  // materialize it unbounded: read through a hard byte cap instead of a
  // FileView, and re-read on inotify events instead of watching the content.
  function reloadRules() {
    rulesReadProc.running = false
    rulesReadProc.running = true
  }

  Process {
    id: rulesReadProc
    command: ["bash", "-c", 'head -c 2097152 "$1" 2>/dev/null || true', "omatidy-rules", root.rulesPath]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        root.rulesLoaded = true  // no file yet: empty is a valid state
        root.applyRulesText(text)
      }
    }
    Component.onCompleted: running = true
  }

  Process {
    id: rulesWatchProc
    command: ["bash", "-c",
      'mkdir -p "$1" && exec inotifywait -m -q -e close_write -e moved_to -e create --format %f "$1"',
      "omatidy-rules-watch", root.configDir]
    stdout: SplitParser {
      onRead: function(line) {
        if (String(line).trim() === "rules.json") rulesDebounce.restart()
      }
    }
    Component.onCompleted: running = true
  }

  Timer {
    id: rulesDebounce
    interval: 200
    onTriggered: root.reloadRules()
  }

  function applyRulesText(raw) {
    var s = String(raw || "")
    if (s.length > 2097152) return  // over the cap means a truncated read; keep current rules
    try {
      var parsed = JSON.parse(s)
      if (parsed && Array.isArray(parsed.rules)) root.rules = parsed.rules.slice(0, 500)
    } catch (e) { /* mid-edit file; keep current rules */ }
  }

  // ---------- engine runs ----------

  property string actionRuleId: ""
  property bool actionDry: true

  function preview(id) {
    resultTitle = "PREVIEW — NOTHING TOUCHED"
    startRun(id, true)
  }

  function runNow(id) {
    resultTitle = "APPLIED"
    startRun(id, false)
  }

  function startRun(id, dry) {
    actionRuleId = id
    actionDry = dry
    resultLines = []
    if (!runProc.running) runProc.running = true
  }

  // Run output covers arbitrarily many watched files; cap the bytes before
  // the collector and the lines kept in the model so a huge run can't grow
  // the keep-loaded shell.
  Process {
    id: runProc
    command: ["bash", "-c", 'bash "$1" "${@:2}" | head -c 262144',
      "omatidy-run", root.scriptsDir + "omatidy.sh", "run-rule", root.actionRuleId]
      .concat(root.actionDry ? ["--dry-run"] : [])
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var lines = String(text || "").split("\n")
          .filter(function(l) { return l.trim() !== "" })
          .slice(0, 400)
          .map(function(l) { return l.slice(0, 500) })
        root.resultLines = lines.length ? lines : ["No files match right now."]
      }
    }
  }

  function sweepNow() {
    if (!sweepProc.running) sweepProc.running = true
  }

  Process {
    id: sweepProc
    command: ["bash", "-c", 'bash "$1" sweep | head -c 262144',
      "omatidy-sweep", root.scriptsDir + "omatidy.sh"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var lines = String(text || "").split("\n").filter(function(l) { return l.trim() !== "" })
        for (var i = 0; i < lines.length && i < 400; i++) root.pushActivity(lines[i])
      }
    }
  }

  // ---------- watcher ----------

  function setWatching(on) {
    root.watching = on
    watchMarkerProc.running = true
  }

  Process {
    id: watchMarkerProc
    command: ["bash", "-c",
      root.watching ? 'mkdir -p "$(dirname "$1")" && touch "$1"' : 'rm -f "$1"',
      "omatidy-marker", root.watchMarker]
  }

  // Read the marker once at startup (keepLoaded: this component lives for
  // the whole shell session, watcher included, even with the pane closed).
  Process {
    id: watchStateProc
    command: ["bash", "-c", 'test -f "$1"', "omatidy-check", root.watchMarker]
    onExited: function(exitCode) { root.watching = exitCode === 0 }
    Component.onCompleted: running = true
  }

  function pushActivity(line) {
    var next = activity.slice()
    next.unshift(String(line).slice(0, 500))
    root.activity = next.slice(0, 40)
  }

  Process {
    id: watchProc
    running: root.watching
    command: ["bash", root.scriptsDir + "omatidy.sh", "watch"]
    stdout: SplitParser {
      onRead: function(line) {
        if (String(line).trim() !== "") root.pushActivity(String(line))
      }
    }
  }

  // Seed the activity list from the log once per shell session.
  Process {
    id: logTailProc
    command: ["bash", "-c", 'tail -n 20 "$1" 2>/dev/null | tac | head -c 32768', "omatidy-tail", root.logPath]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        if (root.activity.length > 0) return
        var lines = String(text || "").split("\n").filter(function(l) { return l.trim() !== "" })
        root.activity = lines
      }
    }
  }

  // ---------- UI ----------

  PanelWindow {
    id: panel
    visible: root.opened
    anchors { top: true; bottom: true; left: true; right: true }
    color: "transparent"
    WlrLayershell.namespace: "omarchy-omatidy"
    WlrLayershell.layer: WlrLayer.Overlay
    WlrLayershell.keyboardFocus: WlrKeyboardFocus.Exclusive
    exclusionMode: ExclusionMode.Ignore

    Rectangle {
      anchors.fill: parent
      color: root.scrim
    }

    MouseArea {
      anchors.fill: parent
      onClicked: root.dismiss()
    }

    BorderSurface {
      id: card
      width: root.cardWidth
      height: root.cardHeight
      radius: root.cornerRadius
      anchors.centerIn: parent
      color: root.background
      borderSpec: root.borderSpec
      padding: root.contentMargin

      MouseArea { anchors.fill: parent; onClicked: {} }

      Item {
        id: keyCatcher
        anchors.fill: parent
        focus: true

        Keys.priority: Keys.BeforeItem
        Keys.onPressed: function(event) {
          if (event.key === Qt.Key_Escape) {
            if (root.editingId !== "") { root.editingId = ""; root.resultLines = [] }
            else root.dismiss()
            event.accepted = true
          } else if (event.key === Qt.Key_C && event.modifiers === Qt.ControlModifier) {
            root.dismiss()
            event.accepted = true
          } else if (event.key === Qt.Key_Down
                     || (event.key === Qt.Key_J && event.modifiers === Qt.ControlModifier)) {
            root.selectStep(1)
            event.accepted = true
          } else if (event.key === Qt.Key_Up
                     || (event.key === Qt.Key_K && event.modifiers === Qt.ControlModifier)) {
            root.selectStep(-1)
            event.accepted = true
          }
        }

        Row {
          anchors.fill: parent
          anchors.topMargin: card.contentTopInset
          anchors.rightMargin: card.contentRightInset
          anchors.bottomMargin: card.contentBottomInset
          anchors.leftMargin: card.contentLeftInset
          spacing: root.contentMargin

          // ================= LEFT: RULE LIST =================
          Column {
            id: leftPane
            width: root.listWidth
            height: parent.height
            spacing: Style.space(10)

            Row {
              spacing: Style.space(8)

              Text {
                text: "󰃢"
                color: root.foreground
                font.family: root.fontFamily
                font.pixelSize: Style.font.title
                anchors.verticalCenter: parent.verticalCenter
              }
              Text {
                text: "OMATIDY"
                color: root.dim
                font.family: root.fontFamily
                font.pixelSize: Style.font.caption
                font.bold: true
                font.letterSpacing: 1
                anchors.verticalCenter: parent.verticalCenter
              }
            }

            Flickable {
              width: parent.width
              height: parent.height - y - watchRow.height - newRuleButton.height - Style.space(30)
              contentWidth: width
              contentHeight: ruleColumn.implicitHeight
              clip: true
              boundsBehavior: Flickable.StopAtBounds
              interactive: contentHeight > height

              Column {
                id: ruleColumn
                width: parent.width
                spacing: Style.space(2)

                Text {
                  visible: root.rules.length === 0
                  width: ruleColumn.width
                  text: "No rules yet."
                  color: root.dim
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.body
                  wrapMode: Text.WordWrap
                }

                Repeater {
                  model: root.rules

                  Rectangle {
                    id: ruleRow
                    required property var modelData
                    required property int index
                    readonly property bool selected: modelData.id === root.editingId
                    readonly property bool ruleEnabled: modelData.enabled !== false
                    width: ruleColumn.width
                    height: Style.space(44)
                    radius: root.cornerRadius
                    color: selected ? root.selectedBackground
                      : rowMouse.containsMouse ? Style.hoverFillFor(root.foreground, Color.accent)
                      : "transparent"

                    MouseArea {
                      id: rowMouse
                      anchors.fill: parent
                      hoverEnabled: true
                      cursorShape: Qt.PointingHandCursor
                      onClicked: {
                        root.resultLines = []
                        root.editingId = ruleRow.selected ? "" : ruleRow.modelData.id
                      }
                    }

                    Row {
                      anchors.left: parent.left
                      anchors.leftMargin: Style.space(8)
                      anchors.right: parent.right
                      anchors.verticalCenter: parent.verticalCenter
                      spacing: Style.space(8)

                      ToggleSwitch {
                        checked: ruleRow.ruleEnabled
                        foreground: ruleRow.selected ? root.selectedText : root.foreground
                        anchors.verticalCenter: parent.verticalCenter
                        onToggled: root.patchRule(ruleRow.index, { enabled: !ruleRow.ruleEnabled })
                      }

                      Column {
                        width: parent.width - Style.space(60)
                        anchors.verticalCenter: parent.verticalCenter
                        spacing: 0

                        Text {
                          width: parent.width
                          text: ruleRow.modelData.name || "Untitled rule"
                          textFormat: Text.PlainText
                          color: ruleRow.selected ? root.selectedText
                            : ruleRow.ruleEnabled ? root.foreground : root.dim
                          font.family: root.fontFamily
                          font.pixelSize: Style.font.body
                          elide: Text.ElideRight
                        }
                        Text {
                          width: parent.width
                          text: root.prettyPath(ruleRow.modelData.folder)
                          textFormat: Text.PlainText
                          color: ruleRow.selected ? Qt.darker(root.selectedText, 1.3) : root.dim
                          font.family: root.fontFamily
                          font.pixelSize: Style.font.caption
                          elide: Text.ElideMiddle
                        }
                      }
                    }
                  }
                }
              }
            }

            Button {
              id: newRuleButton
              width: parent.width
              text: "+ NEW RULE"
              bordered: true
              foreground: root.foreground
              fontFamily: root.fontFamily
              fontSize: Style.font.caption
              verticalPadding: Style.spacing.controlPaddingY
              onClicked: root.addRule()
            }

            Row {
              id: watchRow
              width: parent.width
              spacing: Style.space(8)

              ToggleSwitch {
                checked: root.watching
                foreground: root.foreground
                anchors.verticalCenter: parent.verticalCenter
                onToggled: root.setWatching(!root.watching)
              }
              Text {
                text: root.watching ? "WATCHING" : "PAUSED"
                color: root.watching ? root.foreground : root.dim
                font.family: root.fontFamily
                font.pixelSize: Style.font.caption
                font.bold: true
                anchors.verticalCenter: parent.verticalCenter
              }

              Item { width: parent.width - Style.space(180); height: 1 }

              Button {
                text: "RUN ALL"
                bordered: false
                foreground: root.dim
                fontFamily: root.fontFamily
                fontSize: Style.font.caption
                verticalPadding: Style.spacing.controlPaddingY
                anchors.verticalCenter: parent.verticalCenter
                onClicked: root.sweepNow()
              }
            }
          }

          Rectangle { width: 1; height: parent.height; color: root.border }

          // ================= RIGHT: EDITOR or ACTIVITY =================
          Flickable {
            width: parent.width - root.listWidth - root.contentMargin * 2 - 1
            height: parent.height
            contentWidth: width
            contentHeight: root.editingRule ? editorColumn.implicitHeight : activityColumn.implicitHeight
            clip: true
            boundsBehavior: Flickable.StopAtBounds
            interactive: contentHeight > height

            // ---- Activity / welcome (no rule selected)
            Column {
              id: activityColumn
              width: parent.width
              spacing: Style.space(8)
              visible: !root.editingRule

              Text {
                width: parent.width
                text: "Rules watch a folder and tidy matching files: move, rename, extract, "
                  + "trash. They run top to bottom and the first match wins per file. "
                  + "Select a rule to edit it, or add one."
                color: root.dim
                font.family: root.fontFamily
                font.pixelSize: Style.font.body
                wrapMode: Text.WordWrap
              }

              Item { width: 1; height: Style.space(6) }

              PanelSectionHeader { text: "ACTIVITY"; foreground: root.foreground; fontFamily: root.fontFamily }

              Text {
                visible: root.activity.length === 0
                text: "Nothing yet. Turn on watching or run a rule."
                color: root.dim
                font.family: root.fontFamily
                font.pixelSize: Style.font.caption
              }

              Repeater {
                model: root.activity

                Text {
                  required property var modelData
                  width: activityColumn.width
                  // Log lines carry filenames from watched folders — untrusted;
                  // PlainText keeps a crafted name from being parsed as markup.
                  text: modelData
                  textFormat: Text.PlainText
                  color: String(modelData).indexOf("error:") >= 0 ? Color.urgent : root.dim
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.caption
                  elide: Text.ElideMiddle
                }
              }
            }

            // ---- Rule editor
            Column {
              id: editorColumn
              width: parent.width
              spacing: Style.space(10)
              visible: !!root.editingRule

              Item {
                width: parent.width
                height: deleteButton.implicitHeight

                TextField {
                  width: parent.width - deleteButton.implicitWidth - Style.space(12)
                  text: root.editingRule ? (root.editingRule.name || "") : ""
                  placeholderText: "Rule name"
                  foreground: root.foreground
                  font.family: root.fontFamily
                  onEditingFinished: if (root.editingRule) root.patchRule(root.editingIndex, { name: text })
                  Keys.onPressed: function(event) {
                    if (event.key === Qt.Key_Escape) { keyCatcher.forceActiveFocus(); event.accepted = true }
                  }
                }

                Button {
                  id: deleteButton
                  anchors.right: parent.right
                  anchors.verticalCenter: parent.verticalCenter
                  text: "DELETE"
                  bordered: false
                  foreground: Color.urgent
                  fontFamily: root.fontFamily
                  fontSize: Style.font.caption
                  verticalPadding: Style.spacing.controlPaddingY
                  onClicked: { var at = root.editingIndex; root.editingId = ""; root.removeRule(at) }
                }
              }

              Row {
                width: parent.width
                spacing: Style.space(8)

                Text {
                  text: "Watch"
                  color: root.dim
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.body
                  anchors.verticalCenter: parent.verticalCenter
                }
                TextField {
                  width: parent.width - Style.space(56)
                  text: root.editingRule ? root.prettyPath(root.editingRule.folder) : ""
                  placeholderText: "~/Downloads"
                  foreground: root.foreground
                  font.family: root.fontFamily
                  onEditingFinished: if (root.editingRule) root.patchRule(root.editingIndex, { folder: text })
                  Keys.onPressed: function(event) {
                    if (event.key === Qt.Key_Escape) { keyCatcher.forceActiveFocus(); event.accepted = true }
                  }
                }
              }

              Row {
                spacing: Style.space(8)

                Dropdown {
                  showLabel: false
                  width: Style.space(80)
                  foreground: root.foreground
                  fontFamily: root.fontFamily
                  value: root.editingRule && root.editingRule.matchAll === false ? "any" : "all"
                  options: [
                    { value: "all", label: "all" },
                    { value: "any", label: "any" }
                  ]
                  onChanged: function(value) {
                    if (root.editingRule) root.patchRule(root.editingIndex, { matchAll: value === "all" })
                  }
                }
                Text {
                  text: "of the following match:"
                  color: root.dim
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.body
                  anchors.verticalCenter: parent.verticalCenter
                }
              }

              Repeater {
                model: root.editingRule ? root.editingRule.conditions : []

                Row {
                  required property var modelData
                  required property int index
                  width: editorColumn.width
                  spacing: Style.space(6)

                  Dropdown {
                    showLabel: false
                    width: Style.space(170)
                    foreground: root.foreground
                    fontFamily: root.fontFamily
                    value: modelData.type
                    options: root.conditionTypes
                    onChanged: function(value) {
                      root.patchList(root.editingIndex, "conditions", index, { type: value })
                    }
                  }

                  TextField {
                    width: parent.width - Style.space(170) - Style.space(44)
                    text: modelData.value || ""
                    placeholderText: root.conditionHint(modelData.type)
                    foreground: root.foreground
                    font.family: root.fontFamily
                    onEditingFinished: root.patchList(root.editingIndex, "conditions", index, { value: text })
                    Keys.onPressed: function(event) {
                      if (event.key === Qt.Key_Escape) { keyCatcher.forceActiveFocus(); event.accepted = true }
                    }
                  }

                  Button {
                    text: "✕"
                    bordered: false
                    foreground: root.dim
                    fontFamily: root.fontFamily
                    fontSize: Style.font.caption
                    verticalPadding: Style.spacing.controlPaddingY
                    anchors.verticalCenter: parent.verticalCenter
                    onClicked: root.patchList(root.editingIndex, "conditions", index, null)
                  }
                }
              }

              Button {
                text: "+ CONDITION"
                bordered: true
                foreground: root.foreground
                fontFamily: root.fontFamily
                fontSize: Style.font.caption
                verticalPadding: Style.spacing.controlPaddingY
                onClicked: root.patchList(root.editingIndex, "conditions", 9999,
                                          { type: "nameContains", value: "" })
              }

              Text {
                text: "Then, in order:"
                color: root.dim
                font.family: root.fontFamily
                font.pixelSize: Style.font.body
              }

              Repeater {
                model: root.editingRule ? root.editingRule.actions : []

                Column {
                  id: actionRow
                  required property var modelData
                  required property int index
                  width: editorColumn.width
                  spacing: Style.space(4)

                  readonly property bool needsDest: modelData.type === "move"
                    || modelData.type === "copy" || modelData.type === "extract"
                  readonly property bool needsPattern: modelData.type === "move"
                    || modelData.type === "copy" || modelData.type === "rename"

                  Row {
                    width: parent.width
                    spacing: Style.space(6)

                    Dropdown {
                      showLabel: false
                      width: Style.space(170)
                      foreground: root.foreground
                      fontFamily: root.fontFamily
                      value: actionRow.modelData.type
                      options: root.actionTypes
                      onChanged: function(value) {
                        root.patchList(root.editingIndex, "actions", actionRow.index, { type: value })
                      }
                    }

                    TextField {
                      visible: actionRow.needsDest
                      width: parent.width - Style.space(170) - Style.space(44)
                      text: actionRow.modelData.dest ? root.prettyPath(actionRow.modelData.dest) : ""
                      placeholderText: actionRow.modelData.type === "extract"
                        ? "same folder, or ~/somewhere"
                        : "~/Documents/Invoices, or ~/Documents/{ext}"
                      foreground: root.foreground
                      font.family: root.fontFamily
                      onEditingFinished: root.patchList(root.editingIndex, "actions", actionRow.index, { dest: text })
                      Keys.onPressed: function(event) {
                        if (event.key === Qt.Key_Escape) { keyCatcher.forceActiveFocus(); event.accepted = true }
                      }
                    }

                    Text {
                      visible: actionRow.modelData.type === "delete"
                      text: "bypasses the trash"
                      color: Color.urgent
                      font.family: root.fontFamily
                      font.pixelSize: Style.font.caption
                      anchors.verticalCenter: parent.verticalCenter
                    }

                    Button {
                      text: "✕"
                      bordered: false
                      foreground: root.dim
                      fontFamily: root.fontFamily
                      fontSize: Style.font.caption
                      verticalPadding: Style.spacing.controlPaddingY
                      anchors.verticalCenter: parent.verticalCenter
                      onClicked: root.patchList(root.editingIndex, "actions", actionRow.index, null)
                    }
                  }

                  TextField {
                    visible: actionRow.needsPattern
                    width: parent.width - Style.space(190)
                    x: Style.space(176)
                    text: actionRow.modelData.pattern || ""
                    placeholderText: actionRow.modelData.type === "rename" ? "{date} {name}" : "keep name, or {date} {name}"
                    foreground: root.foreground
                    font.family: root.fontFamily
                    onEditingFinished: root.patchList(root.editingIndex, "actions", actionRow.index, { pattern: text })
                    Keys.onPressed: function(event) {
                      if (event.key === Qt.Key_Escape) { keyCatcher.forceActiveFocus(); event.accepted = true }
                    }
                  }
                }
              }

              Button {
                text: "+ ACTION"
                bordered: true
                foreground: root.foreground
                fontFamily: root.fontFamily
                fontSize: Style.font.caption
                verticalPadding: Style.spacing.controlPaddingY
                onClicked: root.patchList(root.editingIndex, "actions", 9999,
                                          { type: "move", dest: "", pattern: "" })
              }

              Text {
                width: parent.width
                text: "Tokens: {name} {ext} {date} {year} {month} {day} {today} — they work in "
                  + "destination folders too (~/Docs/{ext} sorts by type), and a pattern ending "
                  + "in a new extension changes it ({name}.md). Files still downloading are "
                  + "left alone."
                color: root.dim
                font.family: root.fontFamily
                font.pixelSize: Style.font.caption
                wrapMode: Text.WordWrap
              }

              Row {
                spacing: Style.space(8)

                Button {
                  text: "PREVIEW"
                  bordered: true
                  foreground: root.foreground
                  fontFamily: root.fontFamily
                  fontSize: Style.font.caption
                  verticalPadding: Style.spacing.controlPaddingY
                  onClicked: root.preview(root.editingId)
                }
                Button {
                  text: "RUN NOW"
                  bordered: true
                  foreground: Color.accent
                  fontFamily: root.fontFamily
                  fontSize: Style.font.caption
                  verticalPadding: Style.spacing.controlPaddingY
                  onClicked: root.runNow(root.editingId)
                }
              }

              Column {
                width: parent.width
                spacing: Style.space(2)
                visible: root.resultLines.length > 0

                Text {
                  text: root.resultTitle
                  color: root.dim
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.caption
                  font.bold: true
                }

                Repeater {
                  model: root.resultLines

                  Text {
                    required property var modelData
                    width: editorColumn.width
                    // Preview/run lines carry filenames — untrusted, render as plain text.
                    text: modelData
                    textFormat: Text.PlainText
                    color: String(modelData).indexOf("error:") >= 0 ? Color.urgent : root.foreground
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.caption
                    wrapMode: Text.WrapAnywhere
                  }
                }
              }
            }
          }
        }
      }
    }
  }
}
