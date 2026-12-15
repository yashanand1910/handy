import Foundation

/// "3d", "2h", "<1h": the bars widget's short form
func roughlyUntil(_ date: Date, at now: Date) -> String {
    let s = max(0, Int(date.timeIntervalSince(now)))
    if s == 0 { return "0m" }
    if s >= 86400 { return "\(s / 86400)d" }
    if s >= 3600 { return "\(s / 3600)h" }
    return "<1h"
}

/// "2h 10m", "3d 4h", "12m"
func untilReset(_ date: Date, at now: Date) -> String {
    let s = max(0, Int(date.timeIntervalSince(now)))
    let d = s / 86400, h = (s % 86400) / 3600, m = (s % 3600) / 60
    if d > 0 { return "\(d)d \(h)h" }
    if h > 0 { return "\(h)h \(m)m" }
    return "\(m)m"
}
