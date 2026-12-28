import Foundation

/// Something the person is told: in the Mac's language for them, and in English for the log.
/// What the code says is the English, and the key to the other languages in `Resources`. Every value in it is a `%@` there.
public struct Message: Sendable, Equatable, ExpressibleByStringInterpolation {
    /// Where the translations are. Only tests change it.
    @TaskLocal static var bundle = Bundle.main

    public let shown, english: String

    /// Text that isn't the launcher's own, such as an answer from SSG.
    public init(verbatim text: String) { (shown, english) = (text, text) }

    public init(stringLiteral text: String) {
        self.init(stringInterpolation: StringInterpolation(only: text))
    }

    public init(stringInterpolation text: StringInterpolation) {
        shown = String(localized: String.LocalizationValue(stringInterpolation: text.shown), bundle: Self.bundle)
        english = text.english
    }

    /// macOS explains its errors only in the Mac's language, so the log gets their names.
    public init(_ error: any Error) {
        shown = error.localizedDescription
        english = Self.name(of: error)
    }

    /// The same words as `strerror`, which knows only English.
    init(errno code: Int32) {
        english = String(cString: strerror(code))
        shown = NSError(domain: NSPOSIXErrorDomain, code: Int(code)).localizedFailureReason ?? english
    }

    private static func name(of error: any Error) -> String {
        let problem = error as NSError
        guard problem.domain.hasSuffix("ErrorDomain") else { return "\(error)" }
        let path = problem.userInfo[NSFilePathErrorKey] as? String, cause = problem.userInfo[NSUnderlyingErrorKey] as? any Error
        return ["\(problem.domain) \(problem.code)", path, cause.map(name)].compactMap(\.self).joined(separator: ", ")
    }

    /// Puts both languages together side by side.
    public struct StringInterpolation: StringInterpolationProtocol {
        fileprivate var shown: String.LocalizationValue.StringInterpolation, english = ""

        public init(literalCapacity: Int, interpolationCount: Int) { shown = .init(literalCapacity: literalCapacity, interpolationCount: interpolationCount) }

        fileprivate init(only text: String) {
            self.init(literalCapacity: text.count, interpolationCount: 0)
            appendLiteral(text)
        }

        public mutating func appendLiteral(_ text: String) {
            shown.appendLiteral(text)
            english += text
        }

        public mutating func appendInterpolation(_ message: Message) {
            shown.appendInterpolation(message.shown)
            english += message.english
        }

        public mutating func appendInterpolation(_ text: String) { appendInterpolation(Message(verbatim: text)) }
        public mutating func appendInterpolation(_ number: Int) { append(number.formatted(), "\(number)") }
        public mutating func appendInterpolation(bytes: Int) {
            let style = ByteCountFormatStyle(style: .file, spellsOutZero: false)
            append(Int64(bytes).formatted(style), Int64(bytes).formatted(style.locale(Locale(identifier: "en_US"))))
        }

        /// In the middle of a sentence.
        public mutating func appendInterpolation(_ language: GameLanguage) {
            let name: Message = switch language {
            case .english: "English"
            case .german: "German"
            case .french: "French"
            }
            appendInterpolation(name)
        }

        private mutating func append(_ shown: String, _ english: String) {
            self.shown.appendInterpolation(shown)
            self.english += english
        }
    }
}

/// Anything that puts a message into other text by accident is most likely writing to the log.
extension Message: CustomStringConvertible, CustomDebugStringConvertible {
    public var description: String { english }
    public var debugDescription: String { english.debugDescription }
}
