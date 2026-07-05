import Foundation
import JavaScriptCore
import Testing

/// Exercises the real `APIGhostInterceptor.js` WebSocket wrapper in a JS engine with a mock native socket,
/// proving capture is a passive tap that never swallows or reorders app delivery (BUG-009).
struct WebSocketInterceptorJSTests {
    private func makeContext() throws -> JSContext {
        let context = try #require(JSContext())
        var thrown: String?
        context.exceptionHandler = { _, exception in thrown = exception?.toString() }

        context.evaluateScript(Self.harness)
        #expect(thrown == nil, "harness setup threw: \(thrown ?? "")")

        let url = try #require(
            Bundle.main.url(forResource: "APIGhostInterceptor", withExtension: "js"),
            "APIGhostInterceptor.js must be bundled with the test host"
        )
        context.evaluateScript(try String(contentsOf: url, encoding: .utf8))
        #expect(thrown == nil, "interceptor install threw: \(thrown ?? "")")

        context.evaluateScript(Self.scenario)
        #expect(thrown == nil, "scenario threw: \(thrown ?? "")")
        return context
    }

    private func result(_ context: JSContext) throws -> [String: Any] {
        let json = try #require(context.objectForKeyedSubscript("__result")?.toString())
        let data = try #require(json.data(using: .utf8))
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test
    func onMessageConsumerReceivesEveryFrameInOrder() throws {
        let result = try result(makeContext())
        #expect(result["delivered"] as? [String] == ["a", "b", "c"],
                "ws.onmessage must receive every text frame, in order, with the interceptor installed")
    }

    @Test
    func addEventListenerConsumerReceivesEveryFrameInOrder() throws {
        let result = try result(makeContext())
        #expect(result["delivered2"] as? [String] == ["x", "y"],
                "an addEventListener('message') consumer must still receive every frame")
    }

    @Test
    func binaryFramesAreDeliveredInOrder() throws {
        let result = try result(makeContext())
        #expect(result["delivered3"] as? [Int] == [1, 2, 3],
                "binary frames must reach ws.onmessage in send order (no async reordering)")
    }

    @Test
    func captureStillObservesEveryFrame() throws {
        let result = try result(makeContext())
        #expect(result["capturedForSocket1"] as? [String] == ["a", "b", "c"],
                "the passive tap must still capture every received frame, in order")
        #expect(result["capturedBinaryCount"] as? Int == 3,
                "binary frames are captured synchronously alongside delivery")
    }

    @Test
    func serviceWorkerControlEmitsCoverageWarning() throws {
        let context = try #require(JSContext())
        var thrown: String?
        context.exceptionHandler = { _, exception in thrown = exception?.toString() }

        context.evaluateScript(Self.harness)
        // A controlled page: `navigator.serviceWorker.controller` is present at document start.
        context.evaluateScript("navigator.serviceWorker = { controller: {}, addEventListener: function() {} };")

        let url = try #require(Bundle.main.url(forResource: "APIGhostInterceptor", withExtension: "js"))
        context.evaluateScript(try String(contentsOf: url, encoding: .utf8))
        #expect(thrown == nil, "interceptor install threw: \(thrown ?? "")")

        let filter = "JSON.stringify(globalThis.__captured.filter(function(m) {"
            + " return m.type === 'coverage_warning' && m.reason === 'service_worker'; }))"
        let value = context.evaluateScript(filter)
        let json = try #require(value?.toString())
        let data = try #require(json.data(using: .utf8))
        let warnings = try #require(try JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        #expect(warnings.count == 1,
                "a service-worker-controlled page must emit exactly one coverage warning")
    }

    @Test
    func noServiceWorkerEmitsNoCoverageWarning() throws {
        // The default harness leaves navigator.serviceWorker undefined — an uncontrolled page.
        let result = try makeContext()
        let filter = "JSON.stringify(globalThis.__captured.filter(function(m) {"
            + " return m.type === 'coverage_warning'; }))"
        let value = result.evaluateScript(filter)
        let json = try #require(value?.toString())
        let data = try #require(json.data(using: .utf8))
        let warnings = try #require(try JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        #expect(warnings.isEmpty, "a page without a service worker must not emit a coverage warning")
    }
}

private extension WebSocketInterceptorJSTests {
    static let harness = """
    globalThis.window = globalThis;
    window.location = { origin: 'https://example.test' };
    globalThis.__captured = [];
    window.webkit = { messageHandlers: { apiGhost: { postMessage: function(m) { globalThis.__captured.push(m); } } } };
    globalThis.console = { log: function() {}, error: function() {} };
    globalThis.navigator = {};
    function XMLHttpRequest() {}
    XMLHttpRequest.prototype.open = function() {};
    XMLHttpRequest.prototype.send = function() {};
    XMLHttpRequest.prototype.setRequestHeader = function() {};

    globalThis.btoa = function(input) {
        const chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
        let output = '';
        let i = 0;
        while (i < input.length) {
            const c1 = input.charCodeAt(i++) & 0xff;
            const has2 = i < input.length;
            const c2 = has2 ? (input.charCodeAt(i++) & 0xff) : 0;
            const has3 = i < input.length;
            const c3 = has3 ? (input.charCodeAt(i++) & 0xff) : 0;
            const e1 = c1 >> 2;
            const e2 = ((c1 & 3) << 4) | (c2 >> 4);
            const e3 = has2 ? (((c2 & 15) << 2) | (c3 >> 6)) : 64;
            const e4 = has3 ? (c3 & 63) : 64;
            output += chars.charAt(e1) + chars.charAt(e2)
                + (e3 === 64 ? '=' : chars.charAt(e3))
                + (e4 === 64 ? '=' : chars.charAt(e4));
        }
        return output;
    };

    class MockWebSocket {
        constructor(url) {
            this.url = url;
            this.protocol = '';
            this.extensions = '';
            this.readyState = 1;
            this.onmessage = null;
            this.onopen = null;
            this.onclose = null;
            this.onerror = null;
            this._listeners = { message: [], open: [], close: [], error: [] };
        }
        addEventListener(type, listener) {
            if (!this._listeners[type]) this._listeners[type] = [];
            this._listeners[type].push(listener);
        }
        removeEventListener(type, listener) {
            const arr = this._listeners[type];
            if (!arr) return;
            const idx = arr.indexOf(listener);
            if (idx >= 0) arr.splice(idx, 1);
        }
        send() {}
        close() { this.readyState = 3; }
        __emit(data) {
            const event = { data: data };
            (this._listeners.message || []).slice().forEach(function(l) {
                if (typeof l === 'function') l.call(this, event);
                else if (l && typeof l.handleEvent === 'function') l.handleEvent(event);
            }, this);
            if (typeof this.onmessage === 'function') this.onmessage.call(this, event);
        }
    }
    MockWebSocket.CONNECTING = 0;
    MockWebSocket.OPEN = 1;
    MockWebSocket.CLOSING = 2;
    MockWebSocket.CLOSED = 3;
    window.WebSocket = MockWebSocket;
    """

    static let scenario = """
    (function() {
        const received = [];
        const ws1 = new window.WebSocket('wss://example.test/socket');
        ws1.onmessage = function(e) { received.push(e.data); };
        ws1.__emit('a'); ws1.__emit('b'); ws1.__emit('c');

        const received2 = [];
        const ws2 = new window.WebSocket('wss://example.test/two');
        ws2.addEventListener('message', function(e) { received2.push(e.data); });
        ws2.__emit('x'); ws2.__emit('y');

        const received3 = [];
        const ws3 = new window.WebSocket('wss://example.test/three');
        ws3.onmessage = function(e) { received3.push(e.data.byteLength); };
        ws3.__emit(new ArrayBuffer(1));
        ws3.__emit(new ArrayBuffer(2));
        ws3.__emit(new ArrayBuffer(3));

        const captured = globalThis.__captured.filter(function(m) {
            return m.type === 'websocket' && m.event === 'message' && m.direction === 'receive';
        });
        globalThis.__result = JSON.stringify({
            delivered: received,
            delivered2: received2,
            delivered3: received3,
            capturedForSocket1: captured.filter(function(m) { return m.url.indexOf('/socket') >= 0; })
                .map(function(m) { return m.data; }),
            capturedBinaryCount: captured.filter(function(m) { return m.messageType === 'binary'; }).length
        });
    })();
    """
}
