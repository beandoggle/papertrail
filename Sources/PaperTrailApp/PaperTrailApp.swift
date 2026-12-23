import AppKit
import PaperTrailCore
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var appState: AppState?

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            appState?.handleOpenedURL(url)
        }
    }
}

@main
struct PaperTrailApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var appState = AppState()

    var body: some Scene {
        WindowGroup("Paper Trail") {
            ContentView(state: appState)
                .onAppear {
                    appDelegate.appState = appState
                    appState.restoreLastLibraryIfAvailable()
                }
                .onOpenURL { url in
                    appState.handleOpenedURL(url)
                }
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Open Paper Trail Folder…") {
                    appState.presentOpenFolderPanel()
                }
                .keyboardShortcut("o", modifiers: [.command])

                Button("Import Documents…") {
                    appState.presentImportFilesPanel()
                }
                .keyboardShortcut("i", modifiers: [.command])
                .disabled(appState.library == nil)

                Divider()

                Button("Set Watch Folder…") {
                    appState.presentSelectWatchFolderPanel()
                }
                .disabled(appState.library == nil)
            }

            CommandMenu("Document") {
                Button("Force OCR") {
                    Task { await appState.forceOCROnSelected() }
                }
                .disabled(appState.selectedRecord == nil)

                Button("Reset OCR") {
                    Task { await appState.resetOCROnSelected() }
                }
                .disabled(appState.selectedRecord == nil)

                Divider()

                Button("Export Original Signed PDF…") {
                    appState.exportSignedOriginalForSelected()
                }
                .disabled(appState.selectedRecord?.isSignedContainer != true)
            }
        }
    }
}
