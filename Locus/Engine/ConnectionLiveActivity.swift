import ActivityKit
import Foundation
import UIKit

@MainActor
final class ConnectionLiveActivity {
    private typealias ConnectionActivity = Activity<ConnectionActivityAttributes>
    typealias Status = ConnectionActivityAttributes.ContentState.Status

    private var activity: ConnectionActivity?
    private var lastStatus: Status?
    private var lastUpdate: Date?
    private var pendingUpdate: Task<Void, Never>?

    init() {
        let previousActivities = ConnectionActivity.activities
        if !previousActivities.isEmpty {
            pendingUpdate = Task {
                for previous in previousActivities {
                    await previous.end(Self.content(for: .disconnected), dismissalPolicy: .immediate)
                }
            }
        }
    }

    func show(_ status: Status) {
        let now = Date()
        if let activity {
            guard activity.activityState != .ended, activity.activityState != .dismissed,
                  status != lastStatus || (status == .connected &&
                    lastUpdate.map { now.timeIntervalSince($0) >= 60 } == true) else { return }

            let previousUpdate = pendingUpdate
            let content = Self.content(for: status, now: now)
            pendingUpdate = Task {
                await previousUpdate?.value
                await activity.update(content)
            }
        } else {
            guard status == .connected, UIApplication.shared.applicationState == .active,
                  ActivityAuthorizationInfo().areActivitiesEnabled else { return }
            do {
                activity = try ConnectionActivity.request(
                    attributes: ConnectionActivityAttributes(),
                    content: Self.content(for: status, now: now),
                    pushType: nil
                )
            } catch {
                return
            }
        }
        lastStatus = status
        lastUpdate = now
    }

    func finish(_ status: Status) {
        guard let activity else { return }
        self.activity = nil
        lastStatus = nil
        lastUpdate = nil

        let previousUpdate = pendingUpdate
        let content = Self.content(for: status)
        let dismissalDate = Date().addingTimeInterval(120)
        pendingUpdate = Task {
            await previousUpdate?.value
            await activity.end(content, dismissalPolicy: .after(dismissalDate))
        }
    }

    private static func content(for status: Status, now: Date = Date())
        -> ActivityContent<ConnectionActivityAttributes.ContentState> {
        ActivityContent(
            state: .init(status: status),
            staleDate: status == .connected ? now.addingTimeInterval(150) : nil
        )
    }
}
