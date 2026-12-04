#if os(Linux)
import Foundation

/// os.Logger's call shape over stderr, which the systemd unit hands to the journal. Each line starts with the
/// sd-daemon `<N>` priority prefix, so `journalctl -p warning` filters as `log show --predicate` would on macOS.
/// Interpolated strings are redacted unless marked `.public`, as os.Logger does, because they can name paths.
struct Logger: Sendable {
    init(subsystem: String, category: String) {}

    func notice(_ message: LogMessage) { write(5, message) }
    func warning(_ message: LogMessage) { write(4, message) }
    func error(_ message: LogMessage) { write(3, message) }
    func fault(_ message: LogMessage) { write(2, message) }

    private func write(_ priority: Int, _ message: LogMessage) {
        FileHandle.standardError.write(Data("<\(priority)>\(message.text)\n".utf8))
    }
}

enum LogPrivacy {
    case `public`
    case `private`
}

struct LogMessage: ExpressibleByStringInterpolation {
    let text: String

    init(stringLiteral value: String) {
        text = value
    }

    init(stringInterpolation: Interpolation) {
        text = stringInterpolation.text
    }

    struct Interpolation: StringInterpolationProtocol {
        var text = ""

        init(literalCapacity: Int, interpolationCount: Int) {
            text.reserveCapacity(literalCapacity)
        }

        mutating func appendLiteral(_ literal: String) {
            text += literal
        }

        mutating func appendInterpolation(_ value: String, privacy: LogPrivacy = .private) {
            text += privacy == .public ? value : "<private>"
        }

        /// os.Logger shows integers by default.
        mutating func appendInterpolation<T: BinaryInteger>(_ value: T) {
            text += String(value)
        }
    }
}
#endif
