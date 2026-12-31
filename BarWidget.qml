import QtQuick
import Quickshell
import qs.Ui
import qs.Commons
import qs.Commons as Commons

BarWidget {
  id: root
  moduleName: "tasr.panel"

  Commons.Translations { id: strings; directory: Qt.resolvedUrl("i18n") }

  // Live state written by tinyasr-dictate (state.json), watched via inotify —
  // no polling, no processes while idle. Carries runtime, settings and history.
  readonly property string statePath: {
    var data = Quickshell.env("XDG_DATA_HOME")
    if (!data) data = Quickshell.env("HOME") + "/.local/share"
    return data + "/tinyasr/state.json"
  }
  readonly property WatchedFile stateFile: WatchedFile { path: root.statePath }

  readonly property var st: {
    try { return JSON.parse(stateFile.text) } catch (e) { return null }
  }
  readonly property bool recording: st !== null && st.phase === "recording"
  readonly property bool daemonUp: st !== null && st.daemon === "up"
  readonly property var sett: st ? (st.settings || null) : null
  readonly property var hist: (st && st.history) ? st.history : []
  readonly property string backend: st ? String(st.backend || "none") : "none"
  readonly property string lastText: st && st.last ? String(st.last.text || "") : ""
  readonly property string lastLang: st && st.last ? String(st.last.lang || "") : ""

  readonly property string cfgDir: {
    var d = Quickshell.env("XDG_CONFIG_HOME")
    if (!d) d = Quickshell.env("HOME") + "/.config"
    return d + "/tinyasr"
  }

  readonly property var langOptions: {
    var opts = [{ value: "auto", label: strings.t("popup.auto") }]
    var ps = sett ? sett.packs : []
    for (var i = 0; i < ps.length; i++)
      opts.push({ value: String(ps[i]), label: String(ps[i]).toUpperCase() })
    return opts
  }

  property bool popupOpen: false
  function close() { popupOpen = false }

  function setOpt(key, value) { root.bar.run("tinyasr-dictate set " + key + " " + value) }
  function openCfg(file) {
    root.popupOpen = false
    root.bar.run("omarchy-launch-editor " + root.cfgDir + "/" + file)
  }

  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  BarIconButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    text: "󰍬"
    slotSize: Style.bar.statusSlot
    active: root.recording
    tooltipText: root.recording ? strings.t("tooltip.recording") : strings.t("tooltip.idle")
    onPressed: function(btn) {
      if (btn === Qt.RightButton) {
        root.bar.run("tinyasr-dictate toggle")
      } else {
        root.popupOpen = !root.popupOpen
      }
    }
  }

  PopupCard {
    id: popup
    anchorItem: root
    bar: root.bar
    owner: root
    open: root.popupOpen
    contentWidth: popup.fittedContentWidth(Style.space(300))
    contentHeight: popup.fittedContentHeight(column.implicitHeight)

    Column {
      id: column
      anchors.fill: parent
      spacing: Style.space(10)

      // ---------- current dictation ----------
      Text {
        textFormat: Text.PlainText
        text: strings.t("popup.title")
        color: Commons.Color.popups.text
        font.family: Style.font.family
        font.pixelSize: Style.font.subtitle
        font.bold: true
        width: parent.width
        elide: Text.ElideRight
      }

      Text {
        textFormat: Text.PlainText
        text: (root.recording ? strings.t("popup.recording") : strings.t("popup.idle"))
              + "  ·  " + (root.daemonUp ? strings.t("popup.daemonUp") : strings.t("popup.daemonDown"))
        color: root.recording ? Commons.Color.accent : Qt.darker(Commons.Color.popups.text, 1.3)
        font.family: Style.font.family
        font.pixelSize: Style.font.body
        width: parent.width
      }

      // The transcript is machine-produced text: PlainText, always.
      Text {
        textFormat: Text.PlainText
        text: root.lastText !== "" ? "[" + root.lastLang + "] " + root.lastText
                                    : strings.t("popup.nothing")
        color: Qt.darker(Commons.Color.popups.text, 1.5)
        font.family: Style.font.family
        font.pixelSize: Style.font.bodySmall
        wrapMode: Text.Wrap
        maximumLineCount: 4
        elide: Text.ElideRight
        width: parent.width
      }

      PanelSeparator { foreground: Commons.Color.popups.text }

      // ---------- settings ----------
      Item {
        width: parent.width
        height: Math.max(langLabel.implicitHeight, langGroup.implicitHeight)

        Text {
          id: langLabel
          anchors.left: parent.left
          anchors.verticalCenter: parent.verticalCenter
          textFormat: Text.PlainText
          text: strings.t("popup.language")
          color: Qt.darker(Commons.Color.popups.text, 1.3)
          font.family: Style.font.family
          font.pixelSize: Style.font.body
        }
        ButtonGroup {
          id: langGroup
          anchors.right: parent.right
          anchors.verticalCenter: parent.verticalCenter
          focusable: false
          options: root.langOptions
          value: root.sett ? String(root.sett.language || "auto") : "auto"
          fontSize: Style.font.bodySmall
          onChanged: function(v) { root.setOpt("language", v) }
        }
      }

      Item {
        width: parent.width
        height: Math.max(typeLabel.implicitHeight, typeSwitch.implicitHeight)

        Text {
          id: typeLabel
          anchors.left: parent.left
          anchors.verticalCenter: parent.verticalCenter
          textFormat: Text.PlainText
          text: strings.t("popup.typeWindow")
          color: Qt.darker(Commons.Color.popups.text, 1.3)
          font.family: Style.font.family
          font.pixelSize: Style.font.body
        }
        ToggleSwitch {
          id: typeSwitch
          anchors.right: parent.right
          anchors.verticalCenter: parent.verticalCenter
          foreground: Commons.Color.popups.text
          checked: root.sett ? root.sett.paste === true : true
          trackHeight: Math.round(typeLabel.font.pixelSize * 1.4)
          onToggled: root.setOpt("paste", !(root.sett && root.sett.paste === true))
        }
      }

      Item {
        width: parent.width
        height: Math.max(notifyLabel.implicitHeight, notifySwitch.implicitHeight)

        Text {
          id: notifyLabel
          anchors.left: parent.left
          anchors.verticalCenter: parent.verticalCenter
          textFormat: Text.PlainText
          text: strings.t("popup.notifications")
          color: Qt.darker(Commons.Color.popups.text, 1.3)
          font.family: Style.font.family
          font.pixelSize: Style.font.body
        }
        ToggleSwitch {
          id: notifySwitch
          anchors.right: parent.right
          anchors.verticalCenter: parent.verticalCenter
          foreground: Commons.Color.popups.text
          checked: root.sett ? root.sett.notify === true : true
          trackHeight: Math.round(notifyLabel.font.pixelSize * 1.4)
          onToggled: root.setOpt("notify", !(root.sett && root.sett.notify === true))
        }
      }

      Item {
        width: parent.width
        height: Math.max(cuesLabel.implicitHeight, cuesSwitch.implicitHeight)

        Text {
          id: cuesLabel
          anchors.left: parent.left
          anchors.verticalCenter: parent.verticalCenter
          textFormat: Text.PlainText
          text: strings.t("popup.cues")
          color: Qt.darker(Commons.Color.popups.text, 1.3)
          font.family: Style.font.family
          font.pixelSize: Style.font.body
        }
        ToggleSwitch {
          id: cuesSwitch
          anchors.right: parent.right
          anchors.verticalCenter: parent.verticalCenter
          foreground: Commons.Color.popups.text
          checked: root.sett ? root.sett.cues === true : true
          trackHeight: Math.round(cuesLabel.font.pixelSize * 1.4)
          onToggled: root.setOpt("cues", !(root.sett && root.sett.cues === true))
        }
      }

      Item {
        width: parent.width
        height: Math.max(modelsLabel.implicitHeight, modelsAction.implicitHeight)

        Text {
          id: modelsLabel
          anchors.left: parent.left
          anchors.verticalCenter: parent.verticalCenter
          textFormat: Text.PlainText
          text: strings.t("popup.models")
          color: Qt.darker(Commons.Color.popups.text, 1.3)
          font.family: Style.font.family
          font.pixelSize: Style.font.body
        }
        Item {
          id: modelsAction
          anchors.right: parent.right
          anchors.verticalCenter: parent.verticalCenter
          height: Math.max(stopModels.implicitHeight, modelsAuto.implicitHeight)
          width: Math.max(stopModels.implicitWidth, modelsAuto.implicitWidth)

          Button {
            id: stopModels
            visible: root.daemonUp
            text: strings.t("popup.stopModels")
            fontSize: Style.font.bodySmall
            onClicked: root.bar.run("tinyasr-dictate daemon-stop")
          }
          Text {
            id: modelsAuto
            visible: !root.daemonUp
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            textFormat: Text.PlainText
            text: strings.t("popup.modelsAuto")
            color: Qt.darker(Commons.Color.popups.text, 1.5)
            font.family: Style.font.family
            font.pixelSize: Style.font.caption
          }
        }
      }

      PanelSeparator { foreground: Commons.Color.popups.text }

      // ---------- recent dictations (click = type it again) ----------
      Column {
        visible: root.hist.length > 0
        width: parent.width
        spacing: Style.space(6)

        Text {
          textFormat: Text.PlainText
          text: strings.t("popup.history")
          color: Qt.darker(Commons.Color.popups.text, 1.4)
          font.family: Style.font.family
          font.pixelSize: Style.font.bodySmall
          font.bold: true
          width: parent.width
        }

        Repeater {
          model: root.hist
          delegate: Item {
            required property var modelData
            required property int index
            width: parent.width
            height: Math.max(timeText.implicitHeight, histText.implicitHeight)

            Text {
              id: timeText
              anchors.left: parent.left
              anchors.verticalCenter: parent.verticalCenter
              text: Qt.formatTime(new Date(modelData.ts), "hh:mm")
              color: Qt.darker(Commons.Color.popups.text, 1.5)
              font.family: Style.font.family
              font.pixelSize: Style.font.caption
            }
            Text {
              id: histText
              anchors.left: timeText.right
              anchors.leftMargin: Style.space(8)
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              textFormat: Text.PlainText
              text: (modelData.lang ? "[" + modelData.lang + "] " : "") + modelData.text
              color: Qt.darker(Commons.Color.popups.text, 1.3)
              font.family: Style.font.family
              font.pixelSize: Style.font.bodySmall
              elide: Text.ElideRight
            }
            MouseArea {
              anchors.fill: parent
              cursorShape: Qt.PointingHandCursor
              onClicked: {
                root.popupOpen = false
                root.bar.run("tinyasr-dictate retype " + (index + 1))
              }
            }
          }
        }
      }

      // ---------- actions ----------
      Button {
        // Offered whenever another backend (or none) owns Omarchy's stock
        // dictation keys; disappears once we are the default.
        visible: root.backend !== "tinyasr"
        anchors.horizontalCenter: parent.horizontalCenter
        text: strings.t("popup.makeDefault")
        tooltipText: strings.t("popup.makeDefaultTip")
        active: true
        onClicked: root.bar.run("tinyasr-dictate make-default")
      }

      Button {
        anchors.horizontalCenter: parent.horizontalCenter
        text: root.recording ? strings.t("popup.stop") : strings.t("popup.toggle")
        onClicked: {
          root.bar.run("tinyasr-dictate toggle")
          root.popupOpen = false
        }
      }

      Row {
        anchors.horizontalCenter: parent.horizontalCenter
        spacing: Style.space(8)

        Button {
          text: strings.t("popup.config")
          fontSize: Style.font.bodySmall
          onClicked: root.openCfg("config.toml")
        }
        Button {
          text: strings.t("popup.vocabulary")
          fontSize: Style.font.bodySmall
          onClicked: root.openCfg("vocab.txt")
        }
      }
    }
  }
}
