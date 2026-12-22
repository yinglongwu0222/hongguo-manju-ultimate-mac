import Foundation

/// Pure routing and state helpers for macOS native IME (`NSTextInputClient`) -> Android text input.
enum TextInputRouter {
    enum Delivery: Equatable {
        case none
        case injectASCII(String)
        case pasteClipboard(String)
    }

    /// Decide whether committed text should use scrcpy's direct ASCII key injection
    /// or `TYPE_SET_CLIPBOARD` with immediate paste (required for Chinese/CJK,
    /// full-width punctuation, emoji, newlines, and long text).
    static func delivery(for rawText: String) -> Delivery {
        let normalized = rawText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let scalars = normalized.unicodeScalars.filter { scalar in
            scalar.value >= 0x20 && scalar.value != 0x7F || scalar == "\n" || scalar == "\t"
        }
        let cleaned = String(String.UnicodeScalarView(scalars))
        guard !cleaned.isEmpty else { return .none }

        let isPrintableASCII = cleaned.unicodeScalars.allSatisfy {
            $0.value >= 0x20 && $0.value <= 0x7E
        }
        if isPrintableASCII, cleaned.utf8.count <= 300 {
            return .injectASCII(cleaned)
        }
        return .pasteClipboard(cleaned)
    }

    /// Parse filtered `dumpsys input_method` output to determine whether an Android
    /// editable text view currently holds input focus (even when the soft IME is disabled).
    static func isEditorActive(in inputMethodDump: String) -> Bool {
        var inputShown = false
        var hasActiveServedConnection = false
        var hasExplicitNullConnection = false
        var hasExplicitNullFocus = false
        var hasNonZeroInputType = false

        for rawLine in inputMethodDump.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.contains("mInputShown=true") {
                inputShown = true
            }
            if line.contains("mCurFocusedWindow=null") {
                hasExplicitNullFocus = true
            }
            if line.hasPrefix("mServedInputConnection=") || line.hasPrefix("mServedInputConnectionWrapper=") {
                if line.hasSuffix("=null") {
                    hasExplicitNullConnection = true
                    hasActiveServedConnection = false
                } else if !line.contains("finished=true") && !line.contains("isActive()=false") {
                    hasActiveServedConnection = true
                    hasExplicitNullConnection = false
                }
            }
            if let value = parseHexOrDecimal(after: "inputType=", in: line), value != 0 {
                hasNonZeroInputType = true
            }
        }

        if inputShown { return true }
        guard !hasExplicitNullFocus, !hasExplicitNullConnection else { return false }
        return hasActiveServedConnection || hasNonZeroInputType
    }

    private static func parseHexOrDecimal(after key: String, in line: String) -> UInt64? {
        guard let range = line.range(of: key) else { return nil }
        let rest = line[range.upperBound...]
        if rest.hasPrefix("0x") || rest.hasPrefix("0X") {
            let digits = rest.dropFirst(2).prefix(while: { $0.isHexDigit })
            return digits.isEmpty ? nil : UInt64(digits, radix: 16)
        }
        let digits = rest.prefix(while: { $0.isNumber })
        return digits.isEmpty ? nil : UInt64(digits)
    }
}
