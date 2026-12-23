import QtQuick
import qs.Commons
import qs.Commons as Commons

// A small labelled pill button in the panel's menu surface tokens. Used for
// the model chip in the header and the permission replies above the input.
Rectangle {
  id: root

  property string label: ""
  property string iconText: ""
  property bool emphasized: false
  property color foreground: Commons.Color.menu.text
  property color accent: Commons.Color.accent
  property string fontFamily: Style.font.menuFamily
  property real fontSize: Style.font.body
  property real labelMaxWidth: 0

  signal clicked()

  readonly property color hoverFill: Util.alpha(foreground, 0.11)
  readonly property color baseFill: Util.alpha(foreground, 0.05)

  implicitWidth: row.implicitWidth + Style.spacing.controlPaddingX * 2
  implicitHeight: Math.max(Style.spacing.controlHeight - Style.space(4), fontSize + Style.spacing.md * 2)
  radius: Style.cornerRadius
  color: mouse.containsMouse ? hoverFill : baseFill
  border.width: Style.spacing.hairline
  border.color: emphasized ? Util.alpha(accent, 0.55) : Util.alpha(foreground, 0.14)
  opacity: enabled ? 1 : 0.45

  Behavior on color { ColorAnimation { duration: Style.duration(80) } }

  Row {
    id: row
    anchors.centerIn: parent
    spacing: Style.spacing.xs

    Text {
      visible: root.iconText !== ""
      anchors.verticalCenter: parent.verticalCenter
      textFormat: Text.PlainText
      text: root.iconText
      color: root.emphasized ? root.accent : root.foreground
      font.family: root.fontFamily
      font.pixelSize: Style.font.iconSmall
    }

    Text {
      id: labelText
      visible: root.label !== ""
      anchors.verticalCenter: parent.verticalCenter
      textFormat: Text.PlainText
      text: root.label
      color: root.emphasized ? root.accent : root.foreground
      font.family: root.fontFamily
      font.pixelSize: root.fontSize
      elide: Text.ElideRight
      width: Math.min(implicitWidth, root.labelMaxWidth > 0 ? root.labelMaxWidth : implicitWidth)
    }
  }

  MouseArea {
    id: mouse
    anchors.fill: parent
    hoverEnabled: true
    cursorShape: Qt.PointingHandCursor
    onClicked: root.clicked()
  }
}
