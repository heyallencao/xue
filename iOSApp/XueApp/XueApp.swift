import SwiftUI

@main
struct XueApp: App {
    var body: some Scene {
        WindowGroup {
            if let preview = ProcessInfo.processInfo.arguments
                .first(where: { $0.hasPrefix("-xuePreview") }) {
                // Visual-audit entry points: launching with one of these
                // arguments opens a secondary page directly so dark/light
                // sweeps can screenshot it without UI driving. Not part of
                // any test contract; the normal app ignores them.
                let model = AppModel()
                NavigationStack {
                    switch preview {
                    case "-xuePreviewGuide": PreparationGuideView(checklist: model.checklist)
                    case "-xuePreviewHistory": TaskHistoryView(store: model.historyStore)
                    case "-xuePreviewSettings": ModelSettingsView()
                    default: ContentView()
                    }
                }
            } else {
                ContentView()
            }
        }
    }
}
