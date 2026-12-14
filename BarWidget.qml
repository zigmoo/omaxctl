import QtQuick
import qs.Commons
import qs.Ui
import "BarServiceBridge.js" as BarServiceBridge

BarWidget {
  id: root
  moduleName: "moo.omaxctl"
  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  property var bridgeService: null
  property var unsubscribeBridge: null
  property var attachedService: null
  readonly property var panel: {
    const api = bar ? bar.shell : null
    const direct = api && typeof api.serviceFor === "function" ? api.serviceFor(moduleName) : null
    return direct || bridgeService
  }
  readonly property bool opened: !!panel && panel.opened
  readonly property bool running: !!panel && panel.runActive

  Translations { id: strings; directory: Qt.resolvedUrl("i18n") }

  function open() { if (panel) panel.openFor(root) }
  function close() { if (panel) panel.close() }
  function toggle() { if (opened) close(); else open() }
  function closeForPopoutSwitch() {}

  function syncAttachment() {
    const next = bar ? panel : null
    if (attachedService && attachedService !== next) attachedService.detach(root)
    attachedService = next
    if (attachedService) attachedService.attach(root)
  }
  onPanelChanged: Qt.callLater(syncAttachment)
  onBarChanged: Qt.callLater(syncAttachment)
  onSettingsChanged: Qt.callLater(syncAttachment)
  Component.onCompleted: unsubscribeBridge = BarServiceBridge.subscribe(function(api) { root.bridgeService = api })
  Component.onDestruction: {
    if (unsubscribeBridge) unsubscribeBridge()
    if (attachedService) attachedService.detach(root)
  }

  BarIconButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    iconComponent: Component {
      OmaXCtlIcon {
        ink: button.active && button.useActiveColor ? button.activeColor : button.foreground
      }
    }
    active: root.opened || root.running
    tooltipText: root.running ? strings.t("tooltip.running") : strings.t("tooltip")
    onPressed: function(mouseButton) { if (mouseButton === Qt.LeftButton) root.toggle() }
  }
}
