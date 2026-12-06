import AppKit
import CoreMedia
import SwiftUI
import VideoToolbox

private enum ReleaseUIMarkers {
    static let professional = "subtitle-factory-ui:professional-v2"
    static let libraryWorkspace = "subtitle-factory-ui:library-workspace-v2"
}

final class NativeAppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        VTRegisterSupplementalVideoDecoderIfAvailable(kCMVideoCodecType_VP9)
        UserDefaults.standard.register(defaults: [
            "SubtitleFactoryUIMarkerPrimary": ReleaseUIMarkers.professional,
            "SubtitleFactoryUIMarkerLayout": ReleaseUIMarkers.libraryWorkspace
        ])
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

@main
struct SubtitleFactoryMacApp: App {
    @NSApplicationDelegateAdaptor(NativeAppDelegate.self) private var appDelegate
    @StateObject private var store = BackendStore()

    var body: some Scene {
        WindowGroup("字幕工厂") {
            MainSplitView()
                .environmentObject(store)
                .tint(ThemePalette.accent)
                .preferredColorScheme(store.appearanceMode == .light ? .light : .dark)
                .frame(minWidth: 1020, minHeight: 680)
                .onAppear {
                    store.startIfNeeded()
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                    store.shutdown()
                }
        }
        .windowStyle(.automatic)
        .windowToolbarStyle(.unified(showsTitle: false))
        .defaultSize(width: 1360, height: 860)
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("设置…") {
                    store.openSettings(tab: store.settingsTab)
                }
                .keyboardShortcut(",", modifiers: .command)
            }
        }

        Window("设置", id: "settings-window") {
            NativeSettingsSheet()
                .environmentObject(store)
                .tint(ThemePalette.accent)
                .preferredColorScheme(store.appearanceMode == .light ? .light : .dark)
                .background(
                    SettingsWindowPolisher()
                        .frame(width: 0, height: 0)
                )
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
    }
}
