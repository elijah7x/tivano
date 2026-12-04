import Foundation

@MainActor
enum TokenUsageFormatting {
    private static let parser: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    private static let spanFormatter: DateIntervalFormatter = {
        let formatter = DateIntervalFormatter()
        formatter.locale = .current
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateTemplate = "MMMdyyyy"
        return formatter
    }()

    private static let monthFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = .current
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.setLocalizedDateFormatFromTemplate("MMM")
        return formatter
    }()

    private static let compactOneDecimalFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.maximumFractionDigits = 1
        return formatter
    }()

    private static let compactTwoDecimalFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.maximumFractionDigits = 2
        return formatter
    }()

    private static let costFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .currency
        formatter.currencyCode = "USD"
        formatter.minimumFractionDigits = 2
        formatter.maximumFractionDigits = 2
        return formatter
    }()

    private static let exactCostFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .currency
        formatter.currencyCode = "USD"
        formatter.minimumFractionDigits = 2
        formatter.maximumFractionDigits = 6
        return formatter
    }()

    static func span(from: String, to: String) -> String {
        guard let first = parser.date(from: from), let last = parser.date(from: to) else { return "\(from) – \(to)" }
        return spanFormatter.string(from: first, to: last)
    }

    static func month(_ day: String) -> String {
        guard let date = parser.date(from: day) else { return day }
        return monthFormatter.string(from: date)
    }

    static func exact(_ value: Int64) -> String {
        value.formatted(.number)
    }

    static func compact(_ value: Int64) -> String {
        let scale: Double
        let template: String
        if value >= 1_000_000_000 { scale = 1_000_000_000; template = "%@B" }
        else if value >= 1_000_000 { scale = 1_000_000; template = "%@M" }
        else if value >= 1_000 { scale = 1_000; template = "%@K" }
        else { return exact(value) }
        let number = scale == 1_000_000_000 ? compactTwoDecimalFormatter : compactOneDecimalFormatter
        let text = number.string(from: NSNumber(value: Double(value) / scale)) ?? exact(value)
        return String(format: Chrome.localized(template), text)
    }

    static func cost(_ value: Decimal, exact: Bool = false) -> String {
        let formatter = exact ? exactCostFormatter : costFormatter
        return formatter.string(from: NSDecimalNumber(decimal: value)) ?? NSDecimalNumber(decimal: value).stringValue
    }
}
