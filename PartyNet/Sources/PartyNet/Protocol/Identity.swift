import Foundation

public struct ControllerID: Codable, Hashable, Sendable, CustomStringConvertible {
    public let rawValue: UUID

    public init(rawValue: UUID = UUID()) {
        self.rawValue = rawValue
    }

    public var description: String { rawValue.uuidString }
}

public struct PlayerID: Codable, Hashable, Sendable, Comparable, Identifiable {
    public let rawValue: UInt8

    public init(_ rawValue: UInt8) {
        self.rawValue = rawValue
    }

    public var id: UInt8 { rawValue }

    public static func < (lhs: PlayerID, rhs: PlayerID) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public enum PlayerKind: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case human
    case bot
}

public enum PlayerMark: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case circle
    case square
    case triangle
    case diamond
    case star
    case hexagon
    case plus
    case ring

    public static func defaultMark(for id: PlayerID) -> PlayerMark {
        allCases[Int(id.rawValue) % allCases.count]
    }

    public static func defaultMark(for id: ControllerID) -> PlayerMark {
        let bytes = id.rawValue.uuid
        let value = Int(bytes.0 ^ bytes.5 ^ bytes.10 ^ bytes.15)
        return allCases[value % allCases.count]
    }
}

public struct PlayerInfo: Codable, Hashable, Sendable, Identifiable {
    public let id: PlayerID
    public var displayName: String
    public let colorHex: String
    public var isConnected: Bool
    public var mark: PlayerMark
    public let kind: PlayerKind

    public init(
        id: PlayerID,
        displayName: String,
        colorHex: String,
        isConnected: Bool = true,
        mark: PlayerMark? = nil,
        kind: PlayerKind = .human
    ) {
        self.id = id
        self.displayName = displayName
        self.colorHex = colorHex
        self.isConnected = isConnected
        self.mark = mark ?? PlayerMark.defaultMark(for: id)
        self.kind = kind
    }

    public var number: Int { Int(id.rawValue) + 1 }
}

public enum DisplayName {
    private final class ScalarMatcher: @unchecked Sendable {
        private let expression: NSRegularExpression

        init(_ pattern: String) {
            expression = try! NSRegularExpression(pattern: pattern)
        }

        func matches(_ scalar: Unicode.Scalar) -> Bool {
            let value = String(scalar)
            let range = NSRange(value.startIndex..<value.endIndex, in: value)
            return expression.firstMatch(in: value, range: range) != nil
        }
    }

    private static let maximumAnalyzedScalars = 128
    private static let leftJoiningMatcher = ScalarMatcher(
        #"^[\p{Joining_Type=Left_Joining}\p{Joining_Type=Dual_Joining}]$"#
    )
    private static let rightJoiningMatcher = ScalarMatcher(
        #"^[\p{Joining_Type=Right_Joining}\p{Joining_Type=Dual_Joining}]$"#
    )
    private static let transparentJoiningMatcher = ScalarMatcher(
        #"^\p{Joining_Type=Transparent}$"#
    )
    private static let dependentVowelMatcher = ScalarMatcher(
        #"^\p{Indic_Syllabic_Category=Vowel_Dependent}$"#
    )

    private struct DefaultIgnorableContext {
        let previousNonTransparent: [Unicode.Scalar?]
        let nextNonTransparent: [Unicode.Scalar?]
        let previousViramaCandidate: [Int?]
        let previousNonspacingBase: [Int?]
        let nextLetterCandidate: [Int?]
    }

    static func boundedForAnalysis(_ value: String) -> String {
        String(String.UnicodeScalarView(
            value.unicodeScalars.prefix(maximumAnalyzedScalars)
        ))
    }

    public static func sanitized(_ candidate: String, fallback: String) -> String {
        let compactCandidate = compact(candidate)
        let compactFallback = compact(fallback)
        let resolved = compactCandidate.isEmpty ? compactFallback : compactCandidate
        return String((resolved.isEmpty ? "Player" : resolved).prefix(24))
    }

    private static func compact(_ value: String) -> String {
        let bounded = boundedForAnalysis(value)
        let normalized = bounded.precomposedStringWithCanonicalMapping
        let scalars = Array(normalized.unicodeScalars.prefix(maximumAnalyzedScalars))
        let permittedIgnorables = permittedDefaultIgnorables(in: scalars)
        let space = Unicode.Scalar(" ")
        let safeScalars = scalars.enumerated().compactMap { index, scalar -> Unicode.Scalar? in
            if scalar.properties.isDefaultIgnorableCodePoint,
               !permittedIgnorables.contains(index) {
                return nil
            }
            if CharacterSet.whitespacesAndNewlines.contains(scalar) { return space }
            if scalar.properties.isBidiControl || scalar.properties.generalCategory == .control { return nil }
            return scalar
        }
        guard safeScalars.contains(where: {
            !CharacterSet.whitespacesAndNewlines.contains($0)
                && !$0.properties.isDefaultIgnorableCodePoint
        }) else { return "" }
        let compact = String(String.UnicodeScalarView(safeScalars))
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        return compact
    }

    private static func permittedDefaultIgnorables(
        in scalars: [Unicode.Scalar]
    ) -> Set<Int> {
        guard scalars.contains(where: { $0.properties.isDefaultIgnorableCodePoint }) else {
            return []
        }
        var permitted: Set<Int> = []
        let context = defaultIgnorableContext(for: scalars)
        let registeredEmojiIgnorables = UnicodeSequenceData
            .registeredEmojiZWJDefaultIgnorableIndices(in: scalars)
        var index = scalars.startIndex
        while index < scalars.endIndex {
            switch scalars[index].value {
            case 0x200C:
                if hasCursiveZWNJContext(at: index, context: context)
                    || hasViramaContext(
                        before: index,
                        in: scalars,
                        context: context,
                        requiresFollowingLetter: true
                    ) {
                    permitted.insert(index)
                }
            case 0x200D:
                if registeredEmojiIgnorables.contains(index)
                    || hasViramaContext(
                        before: index,
                        in: scalars,
                        context: context,
                        requiresFollowingLetter: false
                    ) {
                    permitted.insert(index)
                }
            case 0xFE00...0xFE0F:
                if index > scalars.startIndex,
                   UnicodeSequenceData.isRegisteredVariationSequence(
                    base: scalars[index - 1],
                    selector: scalars[index]
                   ) {
                    permitted.insert(index)
                }
            case 0x1F3F4:
                if let tagEnd = emojiTagSequenceEnd(startingAt: index, in: scalars) {
                    permitted.formUnion((index + 1)...tagEnd)
                    index = tagEnd
                }
            default:
                break
            }
            index += 1
        }
        return permitted
    }

    private static func defaultIgnorableContext(
        for scalars: [Unicode.Scalar]
    ) -> DefaultIgnorableContext {
        var previousNonTransparent = [Unicode.Scalar?](repeating: nil, count: scalars.count)
        var nextNonTransparent = [Unicode.Scalar?](repeating: nil, count: scalars.count)
        var previousViramaCandidate = [Int?](repeating: nil, count: scalars.count)
        var previousNonspacingBase = [Int?](repeating: nil, count: scalars.count)
        var nextLetterCandidate = [Int?](repeating: nil, count: scalars.count)

        var nearestNonTransparent: Unicode.Scalar?
        var nearestViramaCandidate: Int?
        var nearestNonspacingBase: Int?
        for index in scalars.indices {
            let scalar = scalars[index]
            previousNonTransparent[index] = nearestNonTransparent
            previousViramaCandidate[index] = nearestViramaCandidate
            previousNonspacingBase[index] = nearestNonspacingBase
            if !matches(scalar, using: transparentJoiningMatcher) {
                nearestNonTransparent = scalar
            }
            if !(isNonspacingMark(scalar)
                && scalar.properties.canonicalCombiningClass != .virama) {
                nearestViramaCandidate = index
            }
            if !isNonspacingMark(scalar) {
                nearestNonspacingBase = index
            }
        }

        nearestNonTransparent = nil
        var nearestLetterCandidate: Int?
        for index in scalars.indices.reversed() {
            let scalar = scalars[index]
            nextNonTransparent[index] = nearestNonTransparent
            nextLetterCandidate[index] = nearestLetterCandidate
            if !matches(scalar, using: transparentJoiningMatcher) {
                nearestNonTransparent = scalar
            }
            if !(isNonspacingMark(scalar)
                && scalar.properties.canonicalCombiningClass != .notReordered) {
                nearestLetterCandidate = index
            }
        }

        return DefaultIgnorableContext(
            previousNonTransparent: previousNonTransparent,
            nextNonTransparent: nextNonTransparent,
            previousViramaCandidate: previousViramaCandidate,
            previousNonspacingBase: previousNonspacingBase,
            nextLetterCandidate: nextLetterCandidate
        )
    }

    private static func hasCursiveZWNJContext(
        at index: Int,
        context: DefaultIgnorableContext
    ) -> Bool {
        guard let previous = context.previousNonTransparent[index],
              let next = context.nextNonTransparent[index] else { return false }
        return matches(previous, using: leftJoiningMatcher)
            && matches(next, using: rightJoiningMatcher)
    }

    private static func hasViramaContext(
        before index: Int,
        in scalars: [Unicode.Scalar],
        context: DefaultIgnorableContext,
        requiresFollowingLetter: Bool
    ) -> Bool {
        guard let viramaIndex = context.previousViramaCandidate[index],
              scalars[viramaIndex].properties.canonicalCombiningClass == .virama,
              let baseIndex = context.previousNonspacingBase[viramaIndex],
              isLetter(scalars[baseIndex]) else { return false }

        let following = index + 1
        if !requiresFollowingLetter {
            return following >= scalars.endIndex
                || !matches(scalars[following], using: dependentVowelMatcher)
        }
        guard let next = context.nextLetterCandidate[index] else { return false }
        return isLetter(scalars[next])
    }

    private static func emojiTagSequenceEnd(
        startingAt index: Int,
        in scalars: [Unicode.Scalar]
    ) -> Int? {
        var cursor = index + 1
        let firstTag = cursor
        while cursor < scalars.endIndex,
              (0xE0030...0xE0039).contains(scalars[cursor].value)
                || (0xE0061...0xE007A).contains(scalars[cursor].value) {
            cursor += 1
        }
        guard cursor > firstTag, cursor < scalars.endIndex,
              scalars[cursor].value == 0xE007F,
              cursor - index + 1 <= 32 else { return nil }
        let payload = String(String.UnicodeScalarView(
            scalars[firstTag..<cursor].compactMap { Unicode.Scalar($0.value - 0xE0000) }
        ))
        guard UnicodeSequenceData.isValidSubdivisionIdentifier(payload) else { return nil }
        return cursor
    }

    private static func matches(
        _ scalar: Unicode.Scalar,
        using matcher: ScalarMatcher
    ) -> Bool {
        matcher.matches(scalar)
    }

    private static func isNonspacingMark(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.generalCategory == .nonspacingMark
    }

    private static func isLetter(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter:
            true
        default:
            false
        }
    }
}
