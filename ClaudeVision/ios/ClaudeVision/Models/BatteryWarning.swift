import Foundation

/// When to say the glasses battery is getting low: once at 20 %, once more at 10 %, and again
/// only after the glasses have been charged above 30 %. Pure, so it's unit tested.
struct BatteryWarning: Equatable {
    static let thresholds = [20, 10]
    static let rearmAbove = 30

    /// The lowest threshold already announced (nil: none since the last charge).
    private(set) var announced: Int?

    /// Takes a new reading; returns the sentence to say, or nil.
    mutating func update(level: Int?) -> String? {
        guard let level, level >= 0 else { return nil }
        if level > Self.rearmAbove {
            announced = nil
            return nil
        }
        // The lowest threshold this reading is at or below, if it's new.
        guard let threshold = Self.thresholds.filter({ level <= $0 }).min(),
              announced.map({ threshold < $0 }) ?? true else { return nil }
        announced = threshold
        return threshold <= 10
            ? "Glasses battery is at \(level) percent. Charge them soon."
            : "Glasses battery is at \(level) percent."
    }
}
