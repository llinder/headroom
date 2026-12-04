import Foundation
import Synchronization

/// Serves one canned raw response per connection on a background thread.
/// A nil response means "accept, read the request, then stay silent until stop()".
/// With `routes`, each request is answered by its path instead, and the server keeps serving.
final class FakeUnixHTTPServer: Sendable {
    struct Route: Sendable {
        /// nil stays silent until the client gives up and closes.
        var response: [UInt8]?
        var delay: Double = 0
    }

    private enum Behavior: Sendable {
        case fixed(response: [UInt8]?, dripInterval: Double?)
        case routes([String: Route])
    }

    private final class RequestLog: Sendable {
        let paths = Mutex<[String]>([])
    }

    let socketPath: String
    private let log = RequestLog()
    private let directory: String
    private let listenFD: Int32
    private let stopRead: Int32
    private let stopWrite: Int32
    private let finished = DispatchSemaphore(value: 0)
    private let stopped = Mutex(false)

    convenience init(response: [UInt8]?, dripInterval: Double? = nil) throws {
        try self.init(behavior: .fixed(response: response, dripInterval: dripInterval))
    }

    convenience init(routes: [String: Route]) throws {
        try self.init(behavior: .routes(routes))
    }

    /// Request paths in arrival order.
    var requests: [String] { log.paths.withLock { $0 } }

    private init(behavior: Behavior) throws {
        // sun_path is 104 bytes on macOS, so the default temp dir is too long.
        let suffix = UUID().uuidString.prefix(8).lowercased()
        let dir = "/tmp/hr-\(suffix)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let path = dir + "/s"

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        #if os(macOS)
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        #endif
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { dst in
            for (i, b) in bytes.enumerated() { dst[i] = b }
            dst[bytes.count] = 0
        }
        #if os(Linux)
        let fd = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
        // Linux has no SO_NOSIGPIPE, so a client that hangs up mid-response must not kill the test process.
        signal(SIGPIPE, SIG_IGN)
        #else
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        #endif
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard fd >= 0, bound == 0, listen(fd, 8) == 0 else {
            if fd >= 0 { close(fd) }
            throw CocoaError(.fileWriteUnknown)
        }
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else { close(fd); throw CocoaError(.fileWriteUnknown) }

        socketPath = path
        directory = dir
        listenFD = fd
        stopRead = fds[0]
        stopWrite = fds[1]

        let done = finished
        let stopFD = fds[0]
        let requestLog = log
        let thread = Thread {
            switch behavior {
            case .fixed(let response, let dripInterval):
                Self.serve(listenFD: fd, stopFD: stopFD, response: response, dripInterval: dripInterval)
            case .routes(let routes):
                Self.serve(listenFD: fd, stopFD: stopFD, routes: routes, log: requestLog)
            }
            done.signal()
        }
        thread.start()
    }

    func stop() {
        let first = stopped.withLock { state -> Bool in
            defer { state = true }
            return !state
        }
        guard first else { return }
        var byte: UInt8 = 1
        _ = write(stopWrite, &byte, 1)
        _ = finished.wait(timeout: .now() + 5)
        close(listenFD)
        close(stopRead)
        close(stopWrite)
        try? FileManager.default.removeItem(atPath: directory)
    }

    private static func serve(listenFD: Int32, stopFD: Int32, response: [UInt8]?, dripInterval: Double?) {
        while true {
            var fds = [pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0),
                       pollfd(fd: stopFD, events: Int16(POLLIN), revents: 0)]
            guard poll(&fds, 2, -1) >= 0 || errno == EINTR else { return }
            if fds[1].revents != 0 { return }
            guard fds[0].revents & Int16(POLLIN) != 0 else { continue }

            let conn = accept(listenFD, nil, nil)
            guard conn >= 0 else { continue }
            #if os(macOS)
            var one: Int32 = 1
            setsockopt(conn, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            #endif
            _ = drainRequest(conn)

            if let response, let dripInterval {
                for byte in response {
                    var b = byte
                    guard send(conn, &b, 1, 0) == 1 else { break }
                    var wait = [pollfd(fd: stopFD, events: Int16(POLLIN), revents: 0)]
                    if poll(&wait, 1, Int32(dripInterval * 1000)) > 0 { break }
                }
                close(conn)
            } else if let response {
                response.withUnsafeBytes { _ = send(conn, $0.baseAddress, $0.count, 0) }
                close(conn)
            } else {
                var wait = [pollfd(fd: stopFD, events: Int16(POLLIN), revents: 0)]
                _ = poll(&wait, 1, 10_000)
                close(conn)
                return
            }
        }
    }

    private static func serve(listenFD: Int32, stopFD: Int32, routes: [String: Route], log: RequestLog) {
        let notFound = Array("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n".utf8)
        while true {
            var fds = [pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0),
                       pollfd(fd: stopFD, events: Int16(POLLIN), revents: 0)]
            guard poll(&fds, 2, -1) >= 0 || errno == EINTR else { return }
            if fds[1].revents != 0 { return }
            guard fds[0].revents & Int16(POLLIN) != 0 else { continue }

            let conn = accept(listenFD, nil, nil)
            guard conn >= 0 else { continue }
            #if os(macOS)
            var one: Int32 = 1
            setsockopt(conn, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            #endif
            let path = requestPath(drainRequest(conn))
            log.paths.withLock { $0.append(path) }
            let route = routes[path] ?? Route(response: notFound)

            var wait = [pollfd(fd: stopFD, events: Int16(POLLIN), revents: 0)]
            if route.delay > 0, poll(&wait, 1, Int32(route.delay * 1000)) > 0 {
                close(conn)
                return
            }
            if let response = route.response {
                response.withUnsafeBytes { _ = send(conn, $0.baseAddress, $0.count, 0) }
            } else {
                // The client closing its end makes the socket readable, so this returns once it times out.
                var peer = [pollfd(fd: conn, events: Int16(POLLIN), revents: 0),
                            pollfd(fd: stopFD, events: Int16(POLLIN), revents: 0)]
                _ = poll(&peer, 2, 10_000)
            }
            close(conn)
        }
    }

    private static func requestPath(_ request: [UInt8]) -> String {
        let line = String(decoding: request.prefix { $0 != 13 }, as: UTF8.self)
        let parts = line.split(separator: " ")
        return parts.count >= 2 ? String(parts[1]) : ""
    }

    private static func drainRequest(_ conn: Int32) -> [UInt8] {
        var data: [UInt8] = []
        var buf = [UInt8](repeating: 0, count: 4096)
        let terminator: [UInt8] = [13, 10, 13, 10]
        while !data.suffix(4).elementsEqual(terminator) {
            var fds = [pollfd(fd: conn, events: Int16(POLLIN), revents: 0)]
            guard poll(&fds, 1, 2_000) > 0 else { return data }
            let n = buf.withUnsafeMutableBytes { recv(conn, $0.baseAddress, $0.count, 0) }
            if n <= 0 { return data }
            data.append(contentsOf: buf[0..<n])
        }
        return data
    }
}
