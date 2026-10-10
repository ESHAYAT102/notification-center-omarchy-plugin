import QtQuick
import QtQuick.Controls
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Commons as Commons
import qs.Ui

Panel {
  id: root
  moduleName: "esh.notification-center"
  ipcTarget: "esh.notification-center"
  manageIpc: false

  property var anchorItem: null
  property var host: null

  readonly property var service: host && host.service ? host.service : null
  readonly property color foreground: Commons.Color.popups.text
  readonly property string fontFamily: bar ? bar.fontFamily : Style.font.family

  // The panel renders a filtered copy of the notifications service's
  // popupModel. Persisted history is replayed into that model through the
  // service itself (the stock `showHistory` IPC route), so this plugin never
  // reads the service's on-disk storage directly. Rows the service replays
  // (and its empty-history placeholder) are copied here and immediately
  // dismissed from popupModel, so history is only ever shown inside the
  // panel and never flashes past as an OSD toast.
  property ListModel displayModel: ListModel { id: displayModel }
  property real seenThreshold: 0
  property var dismissedKeys: ({})
  // True from the first panel open until the next shell restart. It is what
  // separates rows replayed on our request from toasts restored at startup,
  // which must keep their place on screen until the panel is actually open.
  property bool replayPending: false

  readonly property int modelCount: service && service.popupModel ? service.popupModel.count : 0

  onModelCountChanged: root.syncFromModel()
  readonly property bool unseen: {
    if (!root.service || !root.service.popupModel) return false
    for (var i = 0; i < root.service.popupModel.count; i++) {
      var row = root.service.popupModel.get(i)
      if (row && row.originalId >= 0 && Number(row.timestamp || 0) > root.seenThreshold) return true
    }
    return false
  }

  function open() {
    root.controller.show()
  }

  function close() {
    root.controller.hide()
  }

  function toggle() {
    root.opened ? root.close() : root.open()
  }

  function markSeen() {
    root.seenThreshold = Date.now()
  }

  // Ask the notifications service to replay its persisted history into
  // popupModel. Falls back to the public IPC when the service does not
  // expose the direct method. syncFromModel absorbs the replayed rows the
  // moment they land, so they never flash past as OSD toasts.
  function refreshFromService() {
    root.replayPending = true
    if (root.service && typeof root.service.showRecentHistory === "function") {
      root.service.showRecentHistory()
      return
    }
    historyIpcProc.command = ["omarchy-shell", "notifications", "showHistory"]
    historyIpcProc.running = true
  }

  // Live toast rows carry the service's unique `key`, not a timestamp, so
  // dedup on that when present. Otherwise an (originalId, timestamp) pair
  // with undefined normalised to 0: without the normalisation a live row
  // ("0:undefined") never matches its own copy ("0:0") and every poll tick
  // appends another duplicate while the toast is on screen.
  function rowKey(row) {
    var k = row && row.key
    if (k !== undefined && k !== null && String(k) !== "") return "k:" + String(k)
    var id = (row && row.originalId) || 0
    var ts = (row && row.timestamp) || 0
    return "i:" + String(id) + ":" + String(ts)
  }

  function hasRow(row) {
    var key = root.rowKey(row)
    for (var i = 0; i < root.displayModel.count; i++) {
      if (root.rowKey(root.displayModel.get(i)) === key) return true
    }
    return false
  }

  function appendRow(row) {
    if (!row || row.originalId < 0) return
    if (root.dismissedKeys[root.rowKey(row)]) return
    root.displayModel.append({
      key: row.key || "",
      app: row.app || "", appIcon: row.appIcon || "", summary: row.summary || "",
      body: row.body || "", image: row.image || "", glyph: row.glyph || "",
      exec: row.exec || "", urgency: row.urgency || 0,
      originalId: row.originalId || 0, timestamp: row.timestamp || 0
    })
  }

  // Mirror popupModel into the panel. Rows the service replays on request
  // (replayPending) and its empty-history placeholder are absorbed: copied,
  // then dismissed from the service model so they never surface as toasts.
  // Toasts restored at startup are only absorbed once the panel is opened,
  // and live toasts are reflected but stay on screen where they belong.
  function syncFromModel() {
    if (!root.service || !root.service.popupModel) return
    var pm = root.service.popupModel
    for (var i = pm.count - 1; i >= 0; i--) {
      var row = pm.get(i)
      if (!row) continue
      if (row.originalId < 0) {
        // The "no recent notifications" placeholder: kill it before the toast
        // layer can paint it.
        root.service.dismissPopup(i)
        continue
      }
      // Rows on their way out (clear-all marks them leaving and the exit
      // timer removes them ~200ms later) must never be absorbed: a sync in
      // that window would resurrect them into the freshly cleared model.
      var onWayOut = row.key !== undefined && row.key !== null && String(row.key) !== ""
        && root.service.leaving && root.service.leaving[String(row.key)]
      if (onWayOut) continue
      var restored = typeof root.service.isRestoredRow === "function"
        && root.service.isRestoredRow(row)
      if (restored) {
        if (root.opened || root.replayPending) {
          if (!root.hasRow(row)) root.appendRow(row)
          root.service.dismissPopup(i)
        }
      } else if (root.opened) {
        if (!root.hasRow(row)) root.appendRow(row)
      }
    }
  }

  function liveIndexFor(entry) {
    var pm = root.service && root.service.popupModel ? root.service.popupModel : null
    if (!pm || !entry) return -1
    var k = entry.key
    if (k !== undefined && k !== null && String(k) !== "") {
      for (var i = 0; i < pm.count; i++) {
        var rk = pm.get(i)
        if (rk && String(rk.key) === String(k)) return i
      }
      return -1
    }
    for (var j = 0; j < pm.count; j++) {
      var row = pm.get(j)
      if (row && (row.originalId || 0) === (entry.originalId || 0)
          && (row.timestamp || 0) === (entry.timestamp || 0)) return j
    }
    return -1
  }

  function actOnRow(index) {
    var entry = root.displayModel.get(index)
    if (!entry || !root.service) return
    var li = root.liveIndexFor(entry)
    if (li >= 0 && !root.service.isRestoredRow(root.service.popupModel.get(li))
        && typeof root.service.activate === "function") {
      root.service.activate(String(root.service.popupModel.get(li).key || entry.key || ""))
    } else if (entry.exec) {
      // History row: fire its stored command, or focus the sender app — the
      // same fallback the service uses for restored toasts.
      Util.execDetached(entry.exec)
    } else if (entry.app) {
      var shellPath = Quickshell.env("OMARCHY_PATH")
      focusProc.command = [
        shellPath ? shellPath + "/bin/omarchy-hyprland-focus-app" : "omarchy-hyprland-focus-app",
        String(entry.app)
      ]
      focusProc.running = true
    } else {
      return
    }
    // The opened row leaves the center in every path above; remember its key
    // so a later replay or poll cannot resurrect it.
    root.dismissedKeys[root.rowKey(entry)] = true
    root.displayModel.remove(index)
  }

  function dismissRow(index) {
    var entry = root.displayModel.get(index)
    if (!entry) return
    var li = root.liveIndexFor(entry)
    if (li >= 0 && root.service && !root.service.isRestoredRow(root.service.popupModel.get(li))
        && typeof root.service.dismissPopup === "function") {
      root.service.dismissPopup(li)
    } else {
      // A history row has no live counterpart to dismiss; forget it for the
      // rest of this session so a later replay can't resurrect it.
      root.dismissedKeys[root.rowKey(entry)] = true
    }
    root.displayModel.remove(index)
  }

  // Dismiss the on-screen toasts (the service archives them to history), then
  // wipe the recorded history. Prefer the direct service call: the shared
  // `notifications clear` IPC is shadowed by the stock handler and never
  // reaches this store.
  function clearAll() {
    // Remember everything visible first: clearPopups() only marks rows
    // leaving and the exit timer removes them ~200ms later, so a sync in
    // that window would otherwise re-absorb them. Never reset dismissedKeys
    // here - rows dismissed one by one rely on it to stay forgotten across
    // later history replays.
    for (var i = 0; i < root.displayModel.count; i++)
      root.dismissedKeys[root.rowKey(root.displayModel.get(i))] = true
    if (root.service && root.service.popupModel) {
      var pm = root.service.popupModel
      for (var j = 0; j < pm.count; j++)
        root.dismissedKeys[root.rowKey(pm.get(j))] = true
    }
    root.displayModel.clear()
    if (root.service && typeof root.service.clearPopups === "function")
      root.service.clearPopups()
    if (root.service && typeof root.service.clearHistory === "function") {
      root.service.clearHistory()
      return
    }
    var shellPath = Quickshell.env("OMARCHY_PATH")
    clearIpcProc.command = [
      shellPath ? shellPath + "/bin/omarchy-shell" : "omarchy-shell",
      "notifications", "clear"
    ]
    clearIpcProc.running = true
  }

  function relativeTime(ts) {
    var n = Number(ts || 0)
    if (!n) return ""
    var diff = Math.max(0, Date.now() - n)
    var min = Math.floor(diff / 60000)
    if (min < 1) return "just now"
    if (min < 60) return min + "m ago"
    var hr = Math.floor(min / 60)
    if (hr < 24) return hr + "h ago"
    var d = Math.floor(hr / 24)
    if (d < 7) return d + "d ago"
    var date = new Date(n)
    return (date.getMonth() + 1) + "/" + date.getDate()
  }

  function iconSource(icon) {
    var value = String(icon || "")
    if (value.length === 0) return ""
    if (value.indexOf("file://") === 0 || value.indexOf("image://") === 0) return value
    if (value.charAt(0) === "/") return Util.fileUrl(value)
    return Quickshell.iconPath(value, true)
  }

  function sanitizeBody(body, app, appIcon) {
    var text = String(body || "").replace(/<img[^>]*>/gi, "")
    var source = (String(app || "") + "\n" + String(appIcon || "")).toLowerCase()
    if (source.indexOf("chrom") < 0 && source.indexOf("brave") < 0
        && source.indexOf("vivaldi") < 0 && source.indexOf("microsoft-edge") < 0
        && source.indexOf("opera") < 0) return text
    return text
      .replace(/^\s*<a\b[^>]*>\s*(?:https?:\/\/|www\.)?(?:[a-z0-9-]+\.)+[a-z]{2,}(?::\d+)?(?:\/[^<\s]*)?\s*<\/a>\s*/i, "")
      .replace(/^\s*(?:https?:\/\/|www\.)?(?:[a-z0-9-]+\.)+[a-z]{2,}(?::\d+)?(?:\/\S*)?\s+/i, "")
  }

  onOpenedChanged: {
    if (root.opened) {
      root.refreshFromService()
      root.syncFromModel()
      root.markSeen()
    }
  }

  // Drive absorption from the model's own count signal. A binding on
  // service.popupModel.count through the var-typed `service` property is not
  // guaranteed to re-evaluate, which let the empty-history placeholder slip
  // through as an OSD toast.
  Connections {
    target: root.service ? root.service.popupModel : null
    function onCountChanged() { root.syncFromModel() }
  }

  IpcHandler {
    target: root.ipcTarget
    function open() { root.open() }
    function close() { root.close() }
    function show() { root.open() }
    function hide() { root.close() }
    function toggle() { root.toggle() }
    function clear() { root.clearAll() }
  }

  Timer {
    id: livePoll
    interval: 1000
    running: root.opened
    repeat: true
    onTriggered: root.syncFromModel()
  }

  // The replay batch lands asynchronously (a directory read). onModelCountChanged
  // already fires for each row as it is inserted, so no extra polling is needed.
  Process {
    id: historyIpcProc
    running: false
  }

  Process {
    id: focusProc
    running: false
  }

  Process {
    id: clearIpcProc
    running: false
    onExited: {
      root.displayModel.clear()
      root.syncFromModel()
    }
  }

  KeyboardPanel {
    id: panel
    anchorItem: root.anchorItem
    owner: root.host || root
    bar: root.bar
    open: root.opened
    focusTarget: keyCatcher
    contentWidth: panel.fittedContentWidth(Style.space(340))
    contentHeight: panel.fittedContentHeight(Style.space(500), Style.space(500))

    PanelKeyCatcher {
      id: keyCatcher
      anchors.fill: parent
      onCloseRequested: root.close()
      onTextKey: function(t) {
        if (t === "r" || t === "R") {
          root.refreshFromService()
          root.syncFromModel()
        }
      }

      ScrollView {
        id: scrollArea
        anchors.fill: parent
        clip: true
        ScrollBar.horizontal.policy: ScrollBar.AlwaysOff
        ScrollBar.vertical.policy: panelColumn.implicitHeight > height ? ScrollBar.AsNeeded : ScrollBar.AlwaysOff
        Binding {
          target: scrollArea.contentItem
          property: "interactive"
          value: panelColumn.implicitHeight > scrollArea.height
        }

        Column {
          id: panelColumn
          width: scrollArea.availableWidth
          spacing: Style.space(10)

          Item {
            id: headerRow
            width: parent.width
            height: Math.max(headerTitle.implicitHeight, headerControls.implicitHeight)

            Text {
              id: headerTitle
              anchors.left: parent.left
              anchors.leftMargin: Style.spacing.md
              anchors.verticalCenter: parent.verticalCenter
              text: "Notifications"
              color: root.foreground
              font.family: root.fontFamily
              font.pixelSize: Style.font.title
              font.bold: true
            }

            Row {
              id: headerControls
              anchors.right: parent.right
              anchors.rightMargin: Style.spacing.md
              anchors.verticalCenter: parent.verticalCenter
              spacing: Style.space(12)

              Text {
                id: clearText
                text: "Clear all"
                visible: root.displayModel.count > 0
                color: clearHover.hovered ? Style.hoverStateColor(root.foreground, Commons.Color.accent) : Commons.Color.muted
                font.family: root.fontFamily
                font.pixelSize: Style.font.caption

                MouseArea {
                  id: clearHover
                  anchors.fill: parent
                  anchors.margins: -Style.space(4)
                  hoverEnabled: true
                  cursorShape: Qt.PointingHandCursor
                  onClicked: root.clearAll()
                }
              }
            }
          }

          PanelSeparator {}

          Item {
            id: emptyState
            width: parent.width
            implicitHeight: Style.space(72)
            visible: root.displayModel.count === 0

            Text {
              anchors.centerIn: parent
              text: "No notifications"
              color: Commons.Color.muted
              font.family: root.fontFamily
              font.pixelSize: Style.font.body
            }
          }

          Repeater {
            model: root.displayModel
            delegate: rowComponent
          }
        }
      }
    }
  }

  Component {
    id: rowComponent

    Item {
      id: row
      required property var model
      width: parent ? parent.width : 0

      readonly property int iconSize: Style.space(26)
      readonly property int rowPad: Style.space(6)
      readonly property color rowForeground: root.foreground

      height: Math.max(iconSize + rowPad * 2, textColumn.implicitHeight + rowPad * 2)

      Rectangle {
        anchors.fill: parent
        radius: Style.cornerRadius
        color: rowHover.hovered ? Style.hoverFillFor(row.rowForeground, Commons.Color.accent) : "transparent"
      }

      MouseArea {
        id: rowHover
        anchors.fill: parent
        hoverEnabled: true
        cursorShape: Qt.PointingHandCursor
        onClicked: root.actOnRow(row.model.index)
      }

      Item {
        id: iconSlot
        width: row.iconSize
        height: row.iconSize
        anchors.left: parent.left
        anchors.leftMargin: Style.spacing.md
        anchors.verticalCenter: parent.verticalCenter

        Image {
          id: rowIcon
          anchors.fill: parent
          source: root.iconSource(row.model.image ? row.model.image : row.model.appIcon)
          fillMode: Image.PreserveAspectFit
          sourceSize.width: width * Screen.devicePixelRatio
          sourceSize.height: height * Screen.devicePixelRatio
          visible: status === Image.Ready
        }

        Text {
          id: rowGlyph
          anchors.centerIn: parent
          text: row.model.glyph ? row.model.glyph : "\uf0f3"
          color: row.rowForeground
          font.family: root.fontFamily
          font.pixelSize: Style.font.icon
          visible: !rowIcon.visible
        }
      }

      Column {
        id: textColumn
        anchors.left: iconSlot.right
        anchors.leftMargin: Style.spacing.md
        anchors.right: dismissArea.left
        anchors.rightMargin: Style.spacing.md
        anchors.verticalCenter: parent.verticalCenter
        spacing: Style.space(2)

        Text {
          id: summaryText
          width: parent.width
          text: row.model.summary
          color: row.model.urgency === 2 ? Commons.Color.urgent : row.rowForeground
          font.family: root.fontFamily
          font.pixelSize: Style.font.body
          font.bold: true
          elide: Text.ElideRight
          maximumLineCount: 1
        }

        Text {
          id: bodyText
          width: parent.width
          text: root.sanitizeBody(row.model.body, row.model.app, row.model.appIcon)
          visible: text.length > 0
          color: Util.alpha(row.rowForeground, 0.75)
          font.family: root.fontFamily
          font.pixelSize: Style.font.bodySmall
          elide: Text.ElideRight
          maximumLineCount: 2
          wrapMode: Text.Wrap
        }

        Text {
          id: metaText
          width: parent.width
          text: (row.model.app ? row.model.app : "Notification")
            + (root.relativeTime(row.model.timestamp) ? "  ·  " + root.relativeTime(row.model.timestamp) : "")
          color: Commons.Color.muted
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
          elide: Text.ElideRight
          maximumLineCount: 1
        }
      }

      Item {
        id: dismissArea
        width: row.iconSize
        height: row.iconSize
        anchors.right: parent.right
        anchors.rightMargin: Style.spacing.md
        anchors.verticalCenter: parent.verticalCenter

        Rectangle {
          anchors.fill: parent
          radius: Style.cornerRadius
          color: dismissHover.hovered ? Style.hoverFillFor(row.rowForeground, Commons.Color.accent) : "transparent"
        }

        Text {
          anchors.centerIn: parent
          text: "\uf00d"
          color: dismissHover.hovered ? row.rowForeground : Qt.darker(row.rowForeground, 1.4)
          font.family: root.fontFamily
          font.pixelSize: Style.font.bodySmall
        }

        MouseArea {
          id: dismissHover
          anchors.fill: parent
          hoverEnabled: true
          cursorShape: Qt.PointingHandCursor
          onClicked: root.dismissRow(row.model.index)
        }
      }

      Rectangle {
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.bottom: parent.bottom
        height: 1
        color: Util.alpha(row.rowForeground, 0.08)
      }
    }
  }
}
