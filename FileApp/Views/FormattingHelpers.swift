import Foundation

nonisolated enum FormattingHelpers {
    static func formatDuration(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let total = Int(seconds.rounded(.down))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", locale: Locale.current, hours, minutes, secs)
        }
        return String(format: "%d:%02d", locale: Locale.current, minutes, secs)
    }

    static func formatByteCount(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = [.useAll]
        formatter.includesUnit = true
        formatter.isAdaptive = true
        return formatter.string(fromByteCount: bytes)
    }

    static func formatRate(_ rate: Float) -> String {
        let formatter = NumberFormatter()
        formatter.locale = Locale.current
        formatter.numberStyle = .decimal
        formatter.minimumFractionDigits = (rate == floor(rate)) ? 1 : 0
        formatter.maximumFractionDigits = 2
        let number = formatter.string(from: NSNumber(value: rate)) ?? String(format: "%.2f", rate)
        return "\(number)x"
    }

    static func formatDate(_ date: Date) -> String {
        date.formatted(Date.FormatStyle(date: .long, time: .omitted, locale: .current))
    }

    static func formatRelativeDate(_ date: Date, relativeTo now: Date = .now) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale.current
        formatter.unitsStyle = .short
        return formatter.localizedString(for: date, relativeTo: now)
    }

    static func formatPercent(_ fraction: Double) -> String {
        let clamped = min(1.0, max(0.0, fraction))
        return clamped.formatted(.percent.precision(.fractionLength(0)).locale(.current))
    }
}
