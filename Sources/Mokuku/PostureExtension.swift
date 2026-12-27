import AppKit
import AVFoundation
import SwiftUI

@MainActor
enum PostureExtension {
    static let id = "posture"
    static let title = "同学请注意坐姿！"

    static var registration: ExtensionRegistration {
        ExtensionRegistration(
            id: id, title: title,
            detail: "用摄像头悄悄看住坐姿，歪了轻轻提醒。",
            symbol: "figure.seated.side",
            builtIn: true
        ) { context in
            let model = DiagnosticModel(
                demo: false,
                vision: context.vision,
                lifecycle: context.lifecycle,
                chronicleBus: context.chronicleBus
            )
            model.presence = context.presence
            context.presence.setEyesConnected(true)
            let desktop = DesktopCoordinator(model: model, output: context.bubbles)
            desktop.openPostureSettings = context.openSettings
            if context.restoringAtLaunch, model.settings.resumeOnLaunch, !model.profiles.isEmpty,
               AVCaptureDevice.authorizationStatus(for: .video) == .authorized {
                model.start()
            }
            let usage = context.usage
            return ActiveExtension(
                configuration: { AnyView(PostureSettingsForm(model: model, desktop: desktop)) },
                makeMenu: { desktop.pluginMenu },
                openWindow: {
                    usage.track("posture.open_monitor", surface: "companion")
                    desktop.openMain()
                },
                allowsCompanionShortcut: { model.settings.companionDoubleClickOpensPreview },
                stop: {
                    desktop.shutdown()
                    model.shutdown()
                    context.presence.setEyesConnected(false)
                }
            )
        }
    }

    static func carryForwardInstallation(defaults: UserDefaults = .standard) {
        let previousKey = "plugins.posture"
        guard let previous = defaults.object(forKey: previousKey) as? Bool else { return }
        if defaults.object(forKey: ExtensionManager.preferenceKey) == nil {
            defaults.set([id: previous], forKey: ExtensionManager.preferenceKey)
        }
        defaults.removeObject(forKey: previousKey)
    }
}

@objc(MokukuPosturePluginModule)
@MainActor
final class PosturePluginModule: MokukuPluginModule {
    override class var sortOrder: Int { 10 }
    override class func makeRegistration() -> ExtensionRegistration {
        PostureExtension.registration
    }
}
