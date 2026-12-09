import QtQuick
import QtQuick.Controls
import qs.Commons
import qs.Commons as Commons

TabButton {
  id: tab
  required property bool selected

  function luminance(color) {
    function linear(channel) {
      return channel <= 0.04045 ? channel / 12.92 : Math.pow((channel + 0.055) / 1.055, 2.4)
    }
    return 0.2126 * linear(color.r) + 0.7152 * linear(color.g) + 0.0722 * linear(color.b)
  }

  readonly property color selectedInk: {
    const background = Commons.Color.popups.background
    const paper = luminance(Commons.Color.accent)
    const ink = luminance(background)
    if ((Math.max(paper, ink) + 0.05) / (Math.min(paper, ink) + 0.05) >= 4.5) return background
    return paper >= 0.179 ? "black" : "white"
  }

  checkable: false
  hoverEnabled: true
  focusPolicy: Qt.StrongFocus
  Accessible.checkable: true
  Accessible.checked: selected
  leftPadding: Style.space(7)
  rightPadding: Style.space(7)
  topPadding: Style.space(5)
  bottomPadding: Style.space(7)
  font.family: Style.font.family
  font.pixelSize: Style.font.body
  font.bold: selected

  contentItem: Text {
    text: tab.text
    textFormat: Text.PlainText
    font: tab.font
    horizontalAlignment: Text.AlignHCenter
    verticalAlignment: Text.AlignVCenter
    elide: Text.ElideRight
    color: tab.selected ? tab.selectedInk : Commons.Color.popups.text
  }
  background: Rectangle {
    color: tab.selected ? Commons.Color.accent
      : tab.hovered ? Style.hoverFillFor(Commons.Color.popups.text, Commons.Color.accent) : "transparent"
    border.color: tab.activeFocus ? tab.contentItem.color : "transparent"
    Rectangle {
      objectName: "activeTabIndicator"
      anchors { left: parent.left; right: parent.right; bottom: parent.bottom }
      height: Style.space(3)
      color: tab.selectedInk
      visible: tab.selected
    }
  }
}
