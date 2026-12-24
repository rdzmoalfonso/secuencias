import Foundation

/// Compás musical (por ejemplo, 4/4, 6/8, 3/4).
public struct TimeSignature: Codable, Equatable, Hashable, Sendable, CustomStringConvertible {
    public var numerator: Int
    public var denominator: Int

    public static let common = TimeSignature(numerator: 4, denominator: 4)

    public init(numerator: Int, denominator: Int) {
        self.numerator = numerator
        self.denominator = denominator
    }

    public var isValid: Bool {
        let validDenominators = [1, 2, 4, 8, 16, 32]
        return numerator >= 1 && numerator <= 32 && validDenominators.contains(denominator)
    }

    public var description: String {
        "\(numerator)/\(denominator)"
    }
}

/// Tonalidad musical editable por el usuario (por ejemplo, "C", "G", "Em", "Bb", "F#m").
public struct MusicalKey: Codable, Equatable, Hashable, Sendable, CustomStringConvertible {
    public var rawValue: String

    public init(_ rawValue: String) {
        self.rawValue = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var description: String {
        rawValue
    }
}
