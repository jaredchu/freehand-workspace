import Foundation

/// A local weekly calendar shared by agent and script proposals. No execution authority.
public struct NativeSchedule: Sendable {
    public static let days = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]
    public static let zones = ["Asia/Ho_Chi_Minh", "Etc/UTC", "Asia/Tokyo", "Asia/Kolkata", "Europe/London",
                               "Europe/Berlin", "America/New_York", "America/Los_Angeles", "Australia/Sydney"]

    private let weekdays: Set<String>
    private let hour, minute: Int
    private let calendar: Calendar

    public static func validTime(_ time: String) -> Bool {
        time.wholeMatch(of: #/(?:[01][0-9]|2[0-3]):[0-5][0-9]/#) != nil
    }

    public init?(weekdays: Set<String>, at time: String, zone: String) {
        guard !weekdays.isEmpty, weekdays.isSubset(of: Self.days), Self.validTime(time),
              let hour = Int(time.prefix(2)), let minute = Int(time.suffix(2)),
              Self.zones.contains(zone), let timeZone = TimeZone(identifier: zone) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        self.calendar = calendar
        self.weekdays = weekdays
        self.hour = hour
        self.minute = minute
    }

    /// Preview only. Never include the boundary itself, even inside a grace window.
    /// A later known slot also excludes earlier times after a clock rollback.
    public func nextThree(after boundary: Date, claimedThrough: Date? = nil) -> [Date] {
        let cutoff = max(boundary, claimedThrough ?? boundary)
        guard boundary.timeIntervalSince1970.isFinite, cutoff.timeIntervalSince1970.isFinite,
              claimedThrough?.timeIntervalSince1970.isFinite != false else { return [] }
        let firstDay = calendar.startOfDay(for: cutoff)
        var result: [Date] = []
        // Allow an extra week for a missing wall time. Never choose the second occurrence
        // by searching from the cutoff partway through a repeated hour.
        for offset in 0...35 {
            guard let day = calendar.date(byAdding: .day, value: offset, to: firstDay),
                  let date = slot(on: day), date > (result.last ?? cutoff) else { continue }
            result.append(date)
            if result.count == 3 { return result }
        }
        return []
    }

    /// The newest slot at or before `now`, if it is later than `handled`. An older slot is never returned instead.
    /// Looks back 21 days: a weekly slot can lose one week to a spring clock change, never two in a row.
    public func latest(atOrBefore now: Date, after handled: Date) -> Date? {
        guard now.timeIntervalSince1970.isFinite, handled.timeIntervalSince1970.isFinite else { return nil }
        let today = calendar.startOfDay(for: now)
        for offset in 0...21 {
            guard let day = calendar.date(byAdding: .day, value: -offset, to: today),
                  let date = slot(on: day), date <= now else { continue }
            return date > handled ? date : nil
        }
        return nil
    }

    /// The first occurrence of the wall time on a chosen weekday. Nil on other days and when the time is missing.
    private func slot(on day: Date) -> Date? {
        guard weekdays.contains(Self.days[(calendar.component(.weekday, from: day) + 5) % 7]) else { return nil }
        var match = calendar.dateComponents([.year, .month, .day], from: day)
        match.hour = hour
        match.minute = minute
        match.second = 0
        let start = calendar.startOfDay(for: day).addingTimeInterval(-1)
        return calendar.nextDate(after: start, matching: match, matchingPolicy: .strict, repeatedTimePolicy: .first)
    }
}
