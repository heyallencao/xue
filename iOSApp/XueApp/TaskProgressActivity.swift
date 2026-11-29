@preconcurrency import ActivityKit
import Foundation
import UIKit

/// Status only: chat text and screen content never appear on the lock screen.
@MainActor
final class TaskProgressActivity {
    private var activity: Activity<TaskProgressAttributes>?
    private var lastState: TaskProgressAttributes.ContentState?
    private var updateTask: Task<Void, Never>?
    var notice: String?
    var isActive: Bool { activity != nil }

    func update(conversationID: UUID, state: TaskProgressAttributes.ContentState, enabled: Bool) {
        guard enabled else { end(); return }
        guard state != lastState else { return }
        if activity == nil {
            guard state.isRunning, UIApplication.shared.applicationState == .active else { return }
            guard ActivityAuthorizationInfo().areActivitiesEnabled else {
                notice = "系统未允许实时活动；可在系统设置中开启。"
                return
            }
            do {
                // End stale local activities after a prior process interruption.
                let previous = Activity<TaskProgressAttributes>.activities
                activity = try Activity.request(attributes: TaskProgressAttributes(conversationID: conversationID),
                    content: ActivityContent(state: state, staleDate: Date().addingTimeInterval(150)), pushType: nil)
                for old in previous {
                    Task { await old.end(nil, dismissalPolicy: .immediate) }
                }
                notice = nil
                lastState = state
            } catch {
                notice = "实时活动未能开启；进度仍保留在对话中。"
            }
            return
        }
        guard let activity else { return }
        lastState = state
        let previous = updateTask
        updateTask = Task {
            await previous?.value
            let content = ActivityContent(state: state, staleDate: state.isRunning ? Date().addingTimeInterval(150) : nil)
            if state.isRunning { await activity.update(content) }
            else { await activity.end(content, dismissalPolicy: .after(Date().addingTimeInterval(60))) }
        }
        if !state.isRunning { self.activity = nil }
    }

    func end() {
        guard let activity else { return }
        self.activity = nil
        lastState = nil
        let previous = updateTask
        updateTask = Task {
            await previous?.value
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }
}
