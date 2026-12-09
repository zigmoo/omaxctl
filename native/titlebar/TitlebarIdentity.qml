import QtQuick
import "." as Native

Item {
    id: root
    property var targetWindow
    Native.WindowIdentity { target: root.targetWindow }
}
