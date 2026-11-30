import QtQuick
import Quickshell.Io
import qs.Commons
import qs.Ui

// Bar widget, the size of any other bar icon: a dim brain icon while nothing
// is loaded, the loaded model's short label (e.g. "35B") while one is. The
// tooltip names everything running. Click opens a dropdown to start/stop models.
// Models are defined in models.sh, which also does the status checks.
Panel {
  id: root
  moduleName: "p.aimodels"
  ipcTarget: "p.aimodels"

  readonly property string script: decodeURIComponent(Qt.resolvedUrl("models.sh").toString().replace("file://", ""))
  property var models: []
  property real gpuUsed: 0
  property real gpuTotal: 0
  property string busyId: ""
  // Fall back to theme defaults until the bar is attached.
  readonly property color fg: bar ? bar.foreground : Color.foreground
  readonly property string fontFamily: bar ? bar.fontFamily : Style.font.family

  // Sleeping models (server up, model unloaded) get a "ᶻ" so the tooltip shows
  // what's actually holding memory.
  readonly property var activeAbbrs: models.filter(function(m) { return m.state !== "off" })
    .map(function(m) { return m.state === "sleeping" ? m.abbr + "ᶻ" : m.abbr })
  readonly property bool anyActive: activeAbbrs.length > 0
  // What the bar button shows: the first loaded model, "+" if there are more.
  readonly property var loadedAbbrs: models.filter(function(m) { return m.state === "on" || m.state === "loading" })
    .map(function(m) { return m.abbr })
  readonly property string barLabel: loadedAbbrs.length === 0 ? "" : loadedAbbrs[0] + (loadedAbbrs.length > 1 ? "+" : "")
  readonly property bool anyLoading: models.some(function(m) { return m.state === "loading" })
  readonly property real gpuFree: Math.max(0, gpuTotal - gpuUsed)

  // "open" tells models.sh the dropdown is showing, so it also refreshes
  // tokens/sec (a log read it skips for the background polls).
  function refresh() {
    if (statusProc.running) return
    statusProc.command = opened ? ["bash", script, "status", "open"] : ["bash", script, "status"]
    statusProc.running = true
  }

  function setModel(id, action) {
    if (actionProc.running) return
    busyId = id
    actionProc.command = ["bash", script, action, id]
    actionProc.running = true
  }

  function gb(value) {
    return (value >= 10 ? value.toFixed(0) : value.toFixed(1)) + " GB"
  }

  function needText(m) {
    return (m.needIsEstimate ? "~" : "") + gb(m.needGiB)
  }

  // Speed of the model's last reply; empty for image models and until measured.
  function speedText(m) {
    if (!(m.tokPerSec > 0)) return ""
    return " · " + (m.tokPerSec >= 10 ? m.tokPerSec.toFixed(0) : m.tokPerSec.toFixed(1)) + " tok/s"
  }

  // A stopped or sleeping model only fits if its need is under what's free now.
  function fits(m) {
    return m.gpu === false || m.state === "on" || m.state === "loading" || m.needGiB <= gpuFree
  }

  function detailText(m) {
    if (m.gpu === false) return m.state === "on" ? "Running · no GPU memory" : "Off"
    if (m.state === "on") return "Running · using " + gb(m.usedGiB) + speedText(m)
    if (m.state === "loading") return "Loading… · needs " + needText(m) + speedText(m)
    var head = m.state === "sleeping" ? "Asleep, wakes on use" : "Off"
    var line = head + " · needs " + needText(m) + speedText(m)
    return fits(m) ? line : line + " · won't fit (" + gb(gpuFree) + " free)"
  }

  onOpenedChanged: if (opened) refresh()
  Component.onCompleted: refresh()

  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  Process {
    id: statusProc
    command: ["bash", root.script, "status"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        try {
          var data = JSON.parse(text)
          root.models = data.models || []
          root.gpuUsed = data.gpuUsedGiB || 0
          root.gpuTotal = data.gpuTotalGiB || 0
        } catch (e) {
          // Keep the last good state if one poll returns garbage.
        }
      }
    }
  }

  Process {
    id: actionProc
    onExited: { root.busyId = ""; root.refresh() }
  }

  // Poll faster while the dropdown is open or a model is loading.
  Timer {
    interval: root.opened || root.anyLoading ? 2000 : 10000
    running: true
    repeat: true
    onTriggered: root.refresh()
  }

  BarIconButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    // Always the icon, so the slot stays the size of every other bar button.
    // While a model is loaded the icon is hidden (still clickable) and the
    // label below is drawn in its place: the bar would shrink text set here
    // down to icon size, which is too small to read.
    text: "󰧑"
    opacity: root.barLabel !== "" ? 0 : 0.55
    tooltipText: root.anyActive ? "AI models running: " + root.activeAbbrs.join(", ") : "No AI models running"
    onPressed: function(b) { root.toggle() }
  }

  // Loaded model's label, as large as fits the button's slot.
  Text {
    visible: root.barLabel !== ""
    anchors.centerIn: button
    width: button.width - Style.space(2)
    height: button.height
    horizontalAlignment: Text.AlignHCenter
    verticalAlignment: Text.AlignVCenter
    textFormat: Text.PlainText
    text: root.barLabel
    color: root.fg
    font.family: root.fontFamily
    font.bold: true
    font.pixelSize: Style.font.body * 1.15
    fontSizeMode: Text.HorizontalFit
    minimumPixelSize: 6
  }

  KeyboardPanel {
    id: panel
    anchorItem: button
    owner: root
    bar: root.bar
    open: root.opened
    focusTarget: keyCatcher
    contentWidth: panel.fittedContentWidth(Style.space(420))
    contentHeight: panel.fittedContentHeight(column.implicitHeight)

    PanelKeyCatcher {
      id: keyCatcher
      anchors.fill: parent
      onCloseRequested: root.close()
      onTabRequested: function(direction) { root.switchPanel(direction) }

      Column {
        id: column
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.top: parent.top
        spacing: Style.space(12)

        Item {
          width: parent.width
          implicitHeight: Math.max(titleText.implicitHeight, gpuText.implicitHeight)

          Text {
            id: titleText
            text: "AI Models"
            color: root.fg
            font.family: root.fontFamily
            font.pixelSize: Style.font.title
            font.bold: true
            anchors.left: parent.left
            anchors.verticalCenter: parent.verticalCenter
          }

          Text {
            id: gpuText
            textFormat: Text.PlainText
            text: "GPU " + root.gpuUsed.toFixed(1) + " / " + root.gpuTotal.toFixed(0) + " GB · " + root.gb(root.gpuFree) + " free"
            color: root.fg
            opacity: 0.6
            font.family: root.fontFamily
            font.pixelSize: Style.font.bodySmall
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
          }
        }

        // GPU memory bar, so it's clear whether another model will fit.
        Item {
          width: parent.width
          implicitHeight: Style.space(6)

          Rectangle {
            id: memTrack
            anchors.fill: parent
            radius: height / 2
            color: Qt.rgba(root.fg.r, root.fg.g, root.fg.b, 0.12)
          }

          Rectangle {
            anchors.left: memTrack.left
            height: memTrack.height
            radius: memTrack.radius
            color: root.fg
            width: root.gpuTotal > 0 ? Math.max(height, memTrack.width * Math.min(1, root.gpuUsed / root.gpuTotal)) : 0
            Behavior on width { NumberAnimation { duration: 300; easing.type: Easing.OutCubic } }
          }
        }

        PanelSeparator { foreground: root.fg }

        Repeater {
          model: root.models

          delegate: Item {
            id: row
            required property var modelData

            width: column.width
            implicitHeight: Math.max(labels.implicitHeight, toggleButton.implicitHeight)

            Rectangle {
              id: dot
              width: Style.space(8)
              height: width
              radius: width / 2
              anchors.left: parent.left
              anchors.verticalCenter: parent.verticalCenter
              color: row.modelData.state === "off" ? "transparent" : root.fg
              border.width: 1
              border.color: root.fg
              opacity: row.modelData.state === "off" ? 0.4 : row.modelData.state === "sleeping" ? 0.45 : 1

              SequentialAnimation on opacity {
                running: row.modelData.state === "loading"
                loops: Animation.Infinite
                NumberAnimation { from: 1.0; to: 0.3; duration: 600 }
                NumberAnimation { from: 0.3; to: 1.0; duration: 600 }
              }
            }

            Column {
              id: labels
              anchors.left: dot.right
              anchors.leftMargin: Style.space(10)
              anchors.right: toggleButton.left
              anchors.rightMargin: Style.space(10)
              anchors.verticalCenter: parent.verticalCenter
              spacing: Style.space(1)

              Item {
                width: parent.width
                implicitHeight: nameText.implicitHeight

                Text {
                  id: nameText
                  anchors.left: parent.left
                  anchors.right: address.visible ? address.left : parent.right
                  anchors.rightMargin: Style.space(8)
                  textFormat: Text.PlainText
                  text: row.modelData.name + "  (" + row.modelData.abbr + ")"
                  color: root.fg
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.body
                  elide: Text.ElideRight
                }

                // Endpoint, kept quiet: right-aligned, small and dim.
                Text {
                  id: address
                  anchors.right: parent.right
                  anchors.baseline: nameText.baseline
                  textFormat: Text.PlainText
                  visible: row.modelData.port > 0
                  text: visible ? "127.0.0.1:" + row.modelData.port : ""
                  color: root.fg
                  opacity: 0.4
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.caption
                }
              }

              Text {
                width: parent.width
                textFormat: Text.PlainText
                text: root.detailText(row.modelData)
                // Red when starting it (off) or using it (asleep) wouldn't fit in free GPU memory.
                color: root.fits(row.modelData) ? root.fg : Color.urgent
                opacity: root.fits(row.modelData) ? 0.6 : 1
                font.family: root.fontFamily
                font.pixelSize: Style.font.caption
              }
            }

            Button {
              id: toggleButton
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              text: root.busyId === row.modelData.id ? "…" : (row.modelData.state === "off" ? "Start" : "Stop")
              fontSize: Style.font.bodySmall
              foreground: root.fg
              fontFamily: root.fontFamily
              bordered: true
              active: row.modelData.state !== "off"
              onClicked: root.setModel(row.modelData.id, row.modelData.state === "off" ? "start" : "stop")
            }
          }
        }
      }
    }
  }
}
