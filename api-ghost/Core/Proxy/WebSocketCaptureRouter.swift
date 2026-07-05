import Foundation
import SwiftMITM

/// Owns per-connection WebSocket state for proxy mode and writes decoded frames into the `realtime_connections`
/// / `realtime_messages` tables shared with JS mode. Writes hop to the main actor (RealtimeStore is isolated there).
nonisolated final class WebSocketCaptureRouter: @unchecked Sendable {
    private struct State {
        var sequence = 0
        var sent = 0
        var received = 0
    }

    private let lock = NSLock()
    private var connections: [UUID: State] = [:]

    func open(id: UUID, url: String, permessageDeflate: Bool) {
        withLock { connections[id] = State() }
        let connectionId = id.uuidString
        let extensions = permessageDeflate ? "permessage-deflate" : nil
        Task { @MainActor in
            guard TrafficCapture.shared.isCapturing else { return }
            var connection = RealtimeConnection.create(
                connectionId: connectionId,
                sessionId: TrafficCapture.shared.sessionId,
                connectionType: .websocket,
                url: url
            )
            connection.status = .open
            connection.extensions = extensions
            _ = try? RealtimeStore.shared.saveConnection(connection)
        }
    }

    func frame(_ frame: CapturedWebSocketFrame) {
        let isSend = frame.direction == .clientToServer
        let state = withLock { () -> State? in
            guard var current = connections[frame.connectionID] else { return nil }
            current.sequence += 1
            if isSend { current.sent += 1 } else { current.received += 1 }
            connections[frame.connectionID] = current
            return current
        }
        guard let state else { return }

        let sequence = state.sequence - 1
        let connectionId = frame.connectionID.uuidString
        let direction: MessageDirection = isSend ? .send : .receive
        let eventType = Self.eventType(for: frame.opcode)
        let isText = frame.opcode == .text
        let base64 = isText ? nil : Data(frame.bytes).base64EncodedString()
        let text = isText ? String(bytes: frame.bytes, encoding: .utf8) : nil
        let byteCount = frame.byteCount

        Task { @MainActor in
            guard TrafficCapture.shared.isCapturing else { return }
            let sessionId = TrafficCapture.shared.sessionId
            let message: RealtimeMessage
            if isText {
                message = RealtimeMessage.fromText(
                    connectionId: connectionId,
                    sessionId: sessionId,
                    direction: direction,
                    eventType: eventType,
                    text: text,
                    sequenceNum: sequence
                )
            } else {
                message = RealtimeMessage.fromBinary(
                    connectionId: connectionId,
                    sessionId: sessionId,
                    direction: direction,
                    eventType: eventType,
                    base64Data: base64,
                    originalSize: byteCount,
                    sequenceNum: sequence
                )
            }
            _ = try? RealtimeStore.shared.saveMessage(message)
            try? RealtimeStore.shared.updateConnectionCounters(
                connectionId: connectionId,
                messagesSent: state.sent,
                messagesReceived: state.received
            )
        }
    }

    func close(id: UUID, code: Int?, reason: String?) {
        let counts = withLock { () -> (sent: Int, received: Int)? in
            defer { connections.removeValue(forKey: id) }
            guard let state = connections[id] else { return nil }
            return (state.sent, state.received)
        }
        let connectionId = id.uuidString
        Task { @MainActor in
            try? RealtimeStore.shared.closeConnection(
                connectionId: connectionId,
                status: .closed,
                closeCode: code,
                closeReason: reason,
                messagesSent: counts?.sent,
                messagesReceived: counts?.received
            )
        }
    }

    func reset() {
        withLock { connections.removeAll() }
    }

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    private static func eventType(for opcode: WebSocketOpcode) -> String {
        switch opcode {
        case .ping: return "ping"
        case .pong: return "pong"
        case .connectionClose: return "close"
        case .text, .binary, .continuation: return "message"
        }
    }
}
