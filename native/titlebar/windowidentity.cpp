#include <QtCore/QPointer>
#include <QtGui/QPlatformSurfaceEvent>
#include <QtGui/QWindow>
#include <QtQml/QQmlExtensionPlugin>
#include <QtQml/qqml.h>
#include <QtWaylandClient/private/qwaylandshellsurface_p.h>
#include <QtWaylandClient/private/qwaylandwindow_p.h>

class WindowIdentity : public QObject {
    Q_OBJECT
    Q_PROPERTY(QWindow *target READ target WRITE setTarget NOTIFY targetChanged)

public:
    using QObject::QObject;

    QWindow *target() const { return m_target; }

    void setTarget(QWindow *window) {
        if (m_target == window)
            return;
        if (m_target)
            m_target->removeEventFilter(this);
        m_target = window;
        if (m_target) {
            m_target->installEventFilter(this);
            queueUpdate();
        }
        emit targetChanged();
    }

signals:
    void targetChanged();

protected:
    bool eventFilter(QObject *object, QEvent *event) override {
        if (object == m_target && event->type() == QEvent::PlatformSurface &&
            static_cast<QPlatformSurfaceEvent *>(event)->surfaceEventType() == QPlatformSurfaceEvent::SurfaceCreated)
            queueUpdate();
        return false;
    }

private:
    void queueUpdate() {
        QMetaObject::invokeMethod(this, &WindowIdentity::updateAppId, Qt::QueuedConnection);
    }

    void updateAppId() {
        // The Wayland client classes are private to the Qt version used to build the module.
        if (!m_target || qstrcmp(qVersion(), QT_VERSION_STR) != 0)
            return;
        auto *window = dynamic_cast<QtWaylandClient::QWaylandWindow *>(m_target->handle());
        if (window && window->shellSurface())
            window->shellSurface()->setAppId(QStringLiteral("moo.omaxctl"));
    }

    QPointer<QWindow> m_target;
};

class WindowIdentityPlugin : public QQmlExtensionPlugin {
    Q_OBJECT
    Q_PLUGIN_METADATA(IID QQmlExtensionInterface_iid)

public:
    void registerTypes(const char *uri) override {
        qmlRegisterType<WindowIdentity>(uri, 1, 0, "WindowIdentity");
    }
};

#include "windowidentity.moc"
