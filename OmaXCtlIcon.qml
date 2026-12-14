import QtQuick
import QtQuick.Shapes

// Original OmaXCtl mark: corner control brackets framing a stylized X.
Shape {
    id: root
    implicitWidth: 24
    implicitHeight: 24
    width: 24
    height: 24
    fillMode: Shape.PreserveAspectFit
    preferredRendererType: Shape.CurveRenderer
    property color ink: "#93c5aa"
    ShapePath {
        strokeColor: root.ink
        strokeWidth: 1.8
        capStyle: ShapePath.RoundCap
        joinStyle: ShapePath.RoundJoin
        fillColor: "transparent"
        PathSvg { path: "M7.5 3 H3 V7.5 M16.5 3 H21 V7.5 M21 16.5 V21 H16.5 M7.5 21 H3 V16.5 M16.2 7.5 L7.8 16.5" }
    }
    ShapePath {
        strokeColor: root.ink
        strokeWidth: 1.7
        capStyle: ShapePath.RoundCap
        joinStyle: ShapePath.RoundJoin
        fillColor: "transparent"
        PathSvg { path: "M7.8 7.5 H10.3 L16.2 16.5 H13.7 Z" }
    }
}
