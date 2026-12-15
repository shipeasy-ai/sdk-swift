import Foundation
import ShipeasyCore

// MARK: - Events module: track()
//
//     import ShipeasyCore
//     import ShipeasyEvents
//
//     configureClient(clientKey: "pk_live_…", modules: [EventsModule()])
//     await shipeasyClient()?.track("purchase_completed", properties: ["value": 49.0])
//
// Events ride core's `/collect` transport; this module adds no fetch of its own.

/// The events module: `track(_:properties:)`. Pass it to
/// `configureClient(clientKey:modules:)`.
public struct EventsModule: ShipeasyModule, ShipeasyModuleFactory {
    public let name = "events"
    public init() {}

    package func makeState(
        _ context: ModuleContext,
        dependencies: [String: any ShipeasyModuleState]
    ) -> any ShipeasyModuleState {
        EventsState()
    }
}

/// Marker state: the events module needs nothing beyond core's transport.
final class EventsState: ShipeasyModuleState {}

extension ShipeasyClient {
    /// Record a conversion event for the bound user. Private attributes are
    /// stripped from `properties` before egress. Fire-and-forget. Without
    /// ``EventsModule`` configured: one warning, nothing sent.
    public func track(_ event: String, properties: [String: Any] = [:]) {
        guard modules.has("events") else {
            MissingModule.warn("events", api: "track", add: "EventsModule()", from: "ShipeasyEvents")
            return
        }
        var ev: [String: Any] = [
            "type": "metric",
            "event_name": event,
            "anonymous_id": anonymousId,
            "ts": Int(Date().timeIntervalSince1970 * 1000),
        ]
        if let userId { ev["user_id"] = userId }
        let safeProps = stripPrivate(properties)
        if !safeProps.isEmpty { ev["properties"] = safeProps }
        send(event: ev)
    }
}
