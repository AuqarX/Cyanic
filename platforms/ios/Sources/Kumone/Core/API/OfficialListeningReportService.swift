import Foundation

// MARK: - Official listening report models (fix214)

enum OfficialReportMode: String, CaseIterable, Identifiable {
    case local
    case official

    var id: String { rawValue }
    var title: String { self == .local ? "本机" : "官方" }
    var index: Int { self == .local ? 0 : 1 }
}

enum OfficialReportPlatform: String, CaseIterable, Identifiable {
    case netease
    case qq

    var id: String { rawValue }
    var title: String { self == .netease ? "网易云音乐" : "QQ 音乐" }
    var index: Int { self == .netease ? 0 : 1 }
}

enum OfficialReportPeriod: String, CaseIterable, Identifiable {
    case week
    case month
    case year

    var id: String { rawValue }
    var title: String {
        switch self {
        case .week: return "周"
        case .month: return "月"
        case .year: return "年"
        }
    }
    var index: Int {
        switch self {
        case .week: return 0
        case .month: return 1
        case .year: return 2
        }
    }
}

struct OfficialBarPoint: Identifiable {
    let id: String
    var label: String
    var date: Date?
    var seconds: Int?
    var count: Int?
    var isCurrent: Bool
}

struct OfficialArtistRank: Identifiable {
    let id: String
    var name: String
    var avatarURL: URL?
    var estimatedSeconds: Int
    var playCount: Int
}

struct NetEaseOfficialWeek {
    var totalSeconds: Int?
    var bars: [OfficialBarPoint] = []
    var listenedDays: Int?
    var todaySeconds: Int?
    var todayCount: Int?
    var todayTracks: [Track] = []
    var periodLabel: String = ""
}

struct NetEaseOfficialMonth {
    var totalSeconds: Int?
    var previousTotalSeconds: Int?
    var listenedDays: Int?
    var daysInMonth: Int = 30
    var dayBars: [OfficialBarPoint] = []
    var percent: Double?
    var latestText: String?
    var periodLabel: String = ""
    var monthDate: Date = Date()
}

struct NetEaseOfficialYearEntry: Identifiable {
    var year: Int
    var seconds: Int?
    var count: Int?
    var id: Int { year }
}

struct NetEaseOfficialBundle {
    var totalSeconds: Int?
    var week = NetEaseOfficialWeek()
    var month = NetEaseOfficialMonth()
    var years: [NetEaseOfficialYearEntry] = []
}

struct QQOfficialBundle {
    var weekBars: [OfficialBarPoint] = []
    var weekTotalSeconds: Int?
    var previousWeekTotalSeconds: Int?
    var thirtyDayAverageSeconds: Double?
    var weekArtists: [OfficialArtistRank] = []
    var monthPoints: [OfficialBarPoint] = []
    var monthArtists: [OfficialArtistRank] = []
    var monthTitles: [String] = []
    var years: [OfficialBarPoint] = []
    var yearTopArtists: [Int: OfficialArtistRank] = [:]
}

// MARK: - Formatting / dates

enum OfficialReportFormat {
    static func hoursMinutes(_ seconds: Int?) -> String {
        guard let seconds else { return "—" }
        let total = max(seconds, 0)
        let hours = total / 3_600
        let minutes = (total % 3_600) / 60
        if hours > 0 { return "\(hours)小时\(minutes)分" }
        return "\(minutes)分钟"
    }

    static func hoursMinutesShort(_ seconds: Int?) -> String {
        guard let seconds else { return "—" }
        let total = max(seconds, 0)
        if total >= 3_600 {
            return "\(total / 3_600)小时\((total % 3_600) / 60)分"
        }
        return "\(total / 60)分钟"
    }

    static func minutesText(_ seconds: Int?) -> String {
        guard let seconds else { return "—" }
        return "\(max(seconds, 0) / 60)分钟"
    }

    static func percentText(_ percent: Double?) -> String {
        guard let percent, percent.isFinite else { return "—" }
        let value = percent <= 1 ? percent * 100 : percent
        return "\(Int(value.rounded()))%"
    }

    static func monthDay(_ date: Date) -> String {
        let cal = Calendar.current
        return "\(cal.component(.month, from: date))月\(cal.component(.day, from: date))日"
    }

    static func weekdayShort(_ date: Date) -> String {
        let names = ["日", "一", "二", "三", "四", "五", "六"]
        let weekday = Calendar.current.component(.weekday, from: date)
        return names[min(max(weekday - 1, 0), 6)]
    }
}

enum OfficialReportDates {
    static func parse(_ raw: String?) -> Date? {
        guard let raw else { return nil }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return nil }
        if let number = Int64(text) {
            if number > 1_000_000_000_000 {
                return Date(timeIntervalSince1970: TimeInterval(number) / 1_000)
            }
            if number > 1_000_000_000 {
                return Date(timeIntervalSince1970: TimeInterval(number))
            }
            if text.count == 8 {
                return make(year: Int(text.prefix(4)) ?? 0,
                            month: Int(text.dropFirst(4).prefix(2)) ?? 0,
                            day: Int(text.suffix(2)) ?? 0)
            }
            if text.count == 6 {
                return make(year: Int(text.prefix(4)) ?? 0,
                            month: Int(text.suffix(2)) ?? 0, day: 1)
            }
            if text.count == 4 {
                return make(year: Int(text) ?? 0, month: 1, day: 1)
            }
        }
        let normalized = text.replacingOccurrences(of: "/", with: "-")
        let parts = normalized.split(separator: "-").map(String.init)
        if parts.count == 3, let year = Int(parts[0]), let month = Int(parts[1]),
           let day = Int(parts[2].prefix(2)) {
            return make(year: year, month: month, day: day)
        }
        if parts.count == 2, let first = Int(parts[0]), let second = Int(parts[1].prefix(2)) {
            if first > 1900 { return make(year: first, month: second, day: 1) }
            let year = Calendar.current.component(.year, from: Date())
            return make(year: year, month: first, day: second)
        }
        return nil
    }

    static func make(year: Int, month: Int, day: Int) -> Date? {
        guard year >= 2000, (1...12).contains(month), (1...31).contains(day) else { return nil }
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        return Calendar.current.date(from: components)
    }

    static func compactDay(_ date: Date) -> String {
        let cal = Calendar.current
        return String(format: "%04d%02d%02d",
                      cal.component(.year, from: date),
                      cal.component(.month, from: date),
                      cal.component(.day, from: date))
    }

    static func dashedDay(_ date: Date) -> String {
        let cal = Calendar.current
        return String(format: "%04d-%02d-%02d",
                      cal.component(.year, from: date),
                      cal.component(.month, from: date),
                      cal.component(.day, from: date))
    }

    static func compactMonth(_ date: Date) -> String {
        let cal = Calendar.current
        return String(format: "%04d%02d",
                      cal.component(.year, from: date),
                      cal.component(.month, from: date))
    }

    static func dashedMonth(_ date: Date) -> String {
        let cal = Calendar.current
        return String(format: "%04d-%02d",
                      cal.component(.year, from: date),
                      cal.component(.month, from: date))
    }
}

// MARK: - Tolerant JSON reading

enum OfficialJSON {
    static func normalizedKey(_ key: String) -> String {
        key.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    static func intValue(_ value: Any?) -> Int? {
        switch value {
        case let number as NSNumber:
            return number.intValue
        case let string as String:
            let text = string.trimmingCharacters(in: .whitespaces)
            if let int = Int(text) { return int }
            if let double = Double(text) { return Int(double) }
            return nil
        default:
            return nil
        }
    }

    static func doubleValue(_ value: Any?) -> Double? {
        switch value {
        case let number as NSNumber:
            return number.doubleValue
        case let string as String:
            return Double(string.trimmingCharacters(in: .whitespaces))
        default:
            return nil
        }
    }

    static func stringValue(_ value: Any?) -> String? {
        switch value {
        case let string as String:
            return string
        case let number as NSNumber:
            return number.stringValue
        default:
            return nil
        }
    }

    static func findValue(in value: Any, keys: [String]) -> (key: String, value: Any)? {
        for key in keys {
            if let found = findValue(in: value, wanted: normalizedKey(key), depth: 0) {
                return found
            }
        }
        return nil
    }

    private static func findValue(
        in value: Any, wanted: String, depth: Int
    ) -> (key: String, value: Any)? {
        guard depth <= 6 else { return nil }
        if let dict = value as? [String: Any] {
            for (key, child) in dict where normalizedKey(key) == wanted {
                if intValue(child) != nil || doubleValue(child) != nil
                    || stringValue(child) != nil {
                    return (normalizedKey(key), child)
                }
            }
            for child in dict.values {
                if let found = findValue(in: child, wanted: wanted, depth: depth + 1) {
                    return found
                }
            }
        } else if let array = value as? [Any] {
            for child in array {
                if let found = findValue(in: child, wanted: wanted, depth: depth + 1) {
                    return found
                }
            }
        }
        return nil
    }

    static func findInt(in value: Any, keys: [String]) -> Int? {
        guard let found = findValue(in: value, keys: keys) else { return nil }
        return intValue(found.value)
    }

    static func findDouble(in value: Any, keys: [String]) -> Double? {
        guard let found = findValue(in: value, keys: keys) else { return nil }
        return doubleValue(found.value)
    }

    static func findString(in value: Any, keys: [String]) -> String? {
        guard let found = findValue(in: value, keys: keys) else { return nil }
        return stringValue(found.value)
    }

    /// Duration in seconds with unit discipline: key name
    /// wins (minute/ms), otherwise an implausibly large
    /// second count is treated as milliseconds. The cap
    /// keeps a bad server value from overflowing.
    static func findDurationSeconds(in value: Any, keys: [String]) -> Int? {
        guard let found = findValue(in: value, keys: keys),
              let raw = intValue(found.value) else { return nil }
        var seconds = raw
        if found.key.contains("minute") {
            seconds = raw * 60
        } else if found.key.contains("millisecond") || found.key.hasSuffix("ms") {
            seconds = raw / 1_000
        } else if seconds > 60_000_000 {
            seconds = seconds / 1_000
        }
        return min(max(seconds, 0), 40 * 366 * 24 * 3_600)
    }

    static func dictArrays(in value: Any, depth: Int = 0) -> [[[String: Any]]] {
        guard depth <= 5 else { return [] }
        var result: [[[String: Any]]] = []
        if let dict = value as? [String: Any] {
            for child in dict.values {
                result.append(contentsOf: dictArrays(in: child, depth: depth + 1))
            }
        } else if let array = value as? [Any] {
            let dicts = array.compactMap { $0 as? [String: Any] }
            if !dicts.isEmpty { result.append(dicts) }
            for child in array {
                result.append(contentsOf: dictArrays(in: child, depth: depth + 1))
            }
        }
        return result
    }

    /// Numeric arrays with their parent key (fix216):
    /// some report payloads carry daily values as bare
    /// number lists, which dictArrays cannot see.
    static func numericArrays(
        in value: Any, parentKey: String = "", depth: Int = 0
    ) -> [(key: String, values: [Int])] {
        guard depth <= 5 else { return [] }
        var result: [(key: String, values: [Int])] = []
        if let dict = value as? [String: Any] {
            for (key, child) in dict {
                result.append(contentsOf: numericArrays(
                    in: child, parentKey: normalizedKey(key), depth: depth + 1))
            }
        } else if let array = value as? [Any] {
            let numbers = array.compactMap { intValue($0) }
            if numbers.count == array.count, !numbers.isEmpty {
                result.append((parentKey, numbers))
            }
            for child in array {
                result.append(contentsOf: numericArrays(
                    in: child, parentKey: parentKey, depth: depth + 1))
            }
        }
        return result
    }

    /// Date-keyed numeric maps (fix216):
    /// {"20261215": 1234, ...} day tables.
    static func dateKeyedPoints(in value: Any, depth: Int = 0) -> [OfficialBarPoint] {
        guard depth <= 5 else { return [] }
        var best: [OfficialBarPoint] = []
        if let dict = value as? [String: Any] {
            var points: [OfficialBarPoint] = []
            for (key, child) in dict {
                guard let date = OfficialReportDates.parse(key),
                      let raw = intValue(child) else { continue }
                let seconds = raw > 86_400 ? raw / 1_000 : raw
                points.append(OfficialBarPoint(
                    id: "ne-map-\(key)",
                    label: OfficialReportFormat.weekdayShort(date),
                    date: date, seconds: min(max(seconds, 0), 86_400),
                    count: nil, isCurrent: false))
            }
            if points.count >= 2 { best = points }
            for child in dict.values {
                let nested = dateKeyedPoints(in: child, depth: depth + 1)
                if nested.count > best.count { best = nested }
            }
        } else if let array = value as? [Any] {
            for child in array {
                let nested = dateKeyedPoints(in: child, depth: depth + 1)
                if nested.count > best.count { best = nested }
            }
        }
        return best.sorted { ($0.date ?? .distantPast) < ($1.date ?? .distantPast) }
    }

    /// One-line wire-shape summary for diagnostics
    /// (fix216): top keys, data keys, and the first
    /// dict/numeric array shapes, so a device log
    /// names the exact fields the server sent.
    static func shapeSummary(_ payload: [String: Any]) -> String {
        var parts = ["顶键=\(keyNames(payload))"]
        if let data = payload["data"] as? [String: Any] {
            parts.append("data键=\(keyNames(data))")
        } else if let data = payload["data"] as? [Any] {
            parts.append("data=数组\(data.count)")
        } else if payload["data"] == nil {
            parts.append("data=缺失")
        } else {
            parts.append("data=标量")
        }
        let dicts = dictArrays(in: payload)
        if let first = dicts.first, let entry = first.first {
            parts.append("字典数组=\(dicts.count)组 首组\(first.count)条 首条键=\(keyNames(entry))")
        }
        let numerics = numericArrays(in: payload)
        if let first = numerics.first {
            parts.append("数值数组=\(numerics.count)组 首组键=\(first.key) 长\(first.values.count)")
        }
        return parts.joined(separator: " ")
    }

    static func keyNames(_ dict: [String: Any]) -> String {
        dict.keys.sorted().prefix(24).joined(separator: ",")
    }

    static func log(
        _ message: String, _ detail: String, level: DiagnosticLogStore.Level = .info
    ) {
        DiagnosticLogStore.shared.append(
            level: level, category: "官方听歌报告", message: message,
            detail: detail, runCategory: .network)
    }
}

// MARK: - NetEase official report

@MainActor
enum OfficialListeningReportService {
    static func loadNetEase(weekOffset: Int, monthOffset: Int) async -> NetEaseOfficialBundle? {
        guard AccountStore.shared.isLoggedIn else { return nil }
        var bundle = NetEaseOfficialBundle()
        var anySuccess = false

        if let total = await netEaseCall(
            uri: "/api/content/activity/listen/data/total",
            data: [:], operation: "云村足迹总时长") {
            anySuccess = true
            bundle.totalSeconds = OfficialJSON.findDurationSeconds(
                in: total,
                keys: ["totalDuration", "totalListenTime", "listenTime",
                       "totalTime", "duration", "playTime", "total"])
            OfficialJSON.log(
                "网易云总时长字段命中",
                "totalSeconds=\(bundle.totalSeconds.map(String.init) ?? "无") \(OfficialJSON.shapeSummary(total))")
        }

        // fix216: report endTime anchors are period
        // boundaries (week = Saturday 00:00, month =
        // last day 00:00, Asia/Shanghai); an arbitrary
        // "now" timestamp answers code 200 with empty
        // data. The current period omits endTime and
        // prefers the realtime leg, which carries the
        // in-progress week/month the official page
        // shows before Sunday settlement.
        if weekOffset == 0 {
            if let realtime = await netEaseCall(
                uri: "/api/content/activity/listen/data/realtime/report",
                data: ["type": "week"], operation: "云村足迹周实时") {
                let parsed = parseNetEaseWeek(realtime, weekOffset: 0)
                if parsed.totalSeconds != nil || !parsed.bars.isEmpty {
                    anySuccess = true
                    bundle.week = parsed
                }
            }
            if bundle.week.totalSeconds == nil, bundle.week.bars.isEmpty,
               let week = await netEaseCall(
                uri: "/api/content/activity/listen/data/report",
                data: ["type": "week"], operation: "云村足迹周报告") {
                anySuccess = true
                bundle.week = parseNetEaseWeek(week, weekOffset: 0)
            }
        } else if let anchor = Self.weekSaturdayAnchor(weekOffset: weekOffset),
                  let week = await netEaseCall(
                    uri: "/api/content/activity/listen/data/report",
                    data: ["type": "week",
                           "endTime": Int(anchor.timeIntervalSince1970 * 1_000)],
                    operation: "云村足迹周报告") {
            anySuccess = true
            bundle.week = parseNetEaseWeek(week, weekOffset: weekOffset)
        }

        if weekOffset == 0,
           let today = await netEaseCall(
            uri: "/api/content/activity/listen/data/today/song/play/rank",
            data: [:], operation: "云村足迹今日收听") {
            anySuccess = true
            let parsed = parseNetEaseToday(today)
            bundle.week.todayTracks = parsed.tracks
            bundle.week.todayCount = parsed.count
            if bundle.week.todaySeconds == nil {
                bundle.week.todaySeconds = parsed.seconds
            }
        }

        let cal = Self.shanghaiCalendar
        let monthBase = cal.date(byAdding: .month, value: monthOffset, to: Date()) ?? Date()
        let monthStart = cal.date(from: cal.dateComponents([.year, .month], from: monthBase)) ?? monthBase
        if monthOffset == 0 {
            if let realtime = await netEaseCall(
                uri: "/api/content/activity/listen/data/realtime/report",
                data: ["type": "month"], operation: "云村足迹月实时") {
                let parsed = parseNetEaseMonth(realtime, monthDate: monthStart)
                if parsed.totalSeconds != nil || !parsed.dayBars.isEmpty {
                    anySuccess = true
                    bundle.month = parsed
                }
            }
            if bundle.month.totalSeconds == nil, bundle.month.dayBars.isEmpty,
               let month = await netEaseCall(
                uri: "/api/content/activity/listen/data/report",
                data: ["type": "month"], operation: "云村足迹月报告") {
                anySuccess = true
                bundle.month = parseNetEaseMonth(month, monthDate: monthStart)
            }
        } else if let anchor = Self.monthLastDayAnchor(monthStart: monthStart),
                  let month = await netEaseCall(
                    uri: "/api/content/activity/listen/data/report",
                    data: ["type": "month",
                           "endTime": Int(anchor.timeIntervalSince1970 * 1_000)],
                    operation: "云村足迹月报告") {
            anySuccess = true
            bundle.month = parseNetEaseMonth(month, monthDate: monthStart)
        }
        if let previousStart = cal.date(byAdding: .month, value: -1, to: monthStart),
           let previousAnchor = Self.monthLastDayAnchor(monthStart: previousStart),
           let previous = await netEaseCall(
            uri: "/api/content/activity/listen/data/report",
            data: ["type": "month",
                   "endTime": Int(previousAnchor.timeIntervalSince1970 * 1_000)],
            operation: "云村足迹上月报告") {
            bundle.month.previousTotalSeconds = OfficialJSON.findDurationSeconds(
                in: previous,
                keys: ["totalDuration", "totalListenTime", "listenTime",
                       "duration", "totalTime", "playTime"])
                ?? Self.barsSecondsSum(previous)
            OfficialJSON.log(
                "网易云上月报告字段命中",
                "previousTotalSeconds=\(bundle.month.previousTotalSeconds.map(String.init) ?? "无") \(OfficialJSON.shapeSummary(previous))")
        }

        if let year = await netEaseCall(
            uri: "/api/content/activity/listen/data/year/report",
            data: [:], operation: "云村足迹年度报告") {
            anySuccess = true
            bundle.years = parseNetEaseYears(year)
        }
        if bundle.years.isEmpty || bundle.years.allSatisfy({ $0.seconds == nil && $0.count == nil }) {
            // The in-progress year has no settled year
            // report; anchor on Dec 31 00:00 of the
            // last completed year (fix216).
            let currentYear = Self.shanghaiCalendar.component(.year, from: Date())
            if let anchor = OfficialReportDates.make(year: currentYear - 1, month: 12, day: 31),
               let yearReport = await netEaseCall(
                uri: "/api/content/activity/listen/data/report",
                data: ["type": "year",
                       "endTime": Int(anchor.timeIntervalSince1970 * 1_000)],
                operation: "云村足迹年报告") {
                let parsed = parseNetEaseYears(yearReport)
                if !parsed.isEmpty {
                    anySuccess = true
                    bundle.years = parsed
                }
            }
        }

        return anySuccess ? bundle : nil
    }

    // MARK: - Period anchors (fix216)

    /// NetEase footprint weeks run Sunday–Saturday in
    /// Asia/Shanghai; report endTime anchors are the
    /// Saturday 00:00 (week), last-day 00:00 (month)
    /// and Dec 31 00:00 (year) of the target period.
    static var shanghaiCalendar: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? .current
        cal.firstWeekday = 1
        return cal
    }

    private static func weekSaturdayAnchor(weekOffset: Int) -> Date? {
        let cal = shanghaiCalendar
        let today = cal.startOfDay(for: Date())
        let weekday = cal.component(.weekday, from: today)
        guard let sunday = cal.date(byAdding: .day, value: -(weekday - 1), to: today),
              let targetSunday = cal.date(byAdding: .day, value: weekOffset * 7, to: sunday) else {
            return nil
        }
        return cal.date(byAdding: .day, value: 6, to: targetSunday)
    }

    private static func monthLastDayAnchor(monthStart: Date) -> Date? {
        let cal = shanghaiCalendar
        guard let days = cal.range(of: .day, in: .month, for: monthStart)?.count else {
            return nil
        }
        return cal.date(byAdding: .day, value: days - 1, to: monthStart)
    }

    private static func barsSecondsSum(_ payload: [String: Any]) -> Int? {
        let bars = parseNetEaseBars(payload)
        let sum = bars.compactMap(\.seconds).reduce(0, +)
        return bars.isEmpty ? nil : sum
    }

    static func loadQQ() async -> QQOfficialBundle? {
        guard QQMusicSessionStore.shared.isLoggedIn else { return nil }
        return await QQDurationReporter.shared.officialReportBundle()
    }

    private static func netEaseCall(
        uri: String, data: [String: Any], operation: String
    ) async -> [String: Any]? {
        do {
            let payload = try await NeteaseCommentLike.readJSON(
                uri: uri, data: data, operation: operation)
            let code = OfficialJSON.findInt(in: payload, keys: ["code"])
            OfficialJSON.log(
                "\(operation) 响应",
                "code=\(code.map(String.init) ?? "无") \(OfficialJSON.shapeSummary(payload))")
            return payload
        } catch {
            OfficialJSON.log(
                "\(operation) 失败", error.localizedDescription, level: .warning)
            return nil
        }
    }

    private static func parseNetEaseWeek(
        _ payload: [String: Any], weekOffset: Int
    ) -> NetEaseOfficialWeek {
        var week = NetEaseOfficialWeek()
        week.totalSeconds = OfficialJSON.findDurationSeconds(
            in: payload,
            keys: ["totalDuration", "totalListenTime", "weekDuration",
                   "listenTime", "duration", "totalTime", "playTime"])
        week.bars = fillWeekBars(parseNetEaseBars(payload), weekOffset: weekOffset)
        if week.totalSeconds == nil {
            let sum = week.bars.compactMap(\.seconds).reduce(0, +)
            week.totalSeconds = week.bars.isEmpty ? nil : sum
        }
        week.listenedDays = OfficialJSON.findInt(
            in: payload, keys: ["listenDays", "listenedDays", "dayCount", "activeDays", "days"])
            ?? (week.bars.isEmpty ? nil : week.bars.filter { ($0.seconds ?? 0) > 0 }.count)
        week.todaySeconds = week.bars.first(where: { $0.isCurrent })?.seconds
            ?? week.bars.last?.seconds
        if let first = week.bars.first?.date, let last = week.bars.last?.date {
            week.periodLabel = "\(OfficialReportFormat.monthDay(first))-\(OfficialReportFormat.monthDay(last))"
        } else {
            week.periodLabel = "本周收听"
        }
        OfficialJSON.log(
            "网易云周报告字段命中",
            "totalSeconds=\(week.totalSeconds.map(String.init) ?? "无") bars=\(week.bars.count) listenedDays=\(week.listenedDays.map(String.init) ?? "无") \(OfficialJSON.shapeSummary(payload))")
        return week
    }

    /// Fill a Sunday–Saturday seven-day grid (fix216):
    /// sparse official bars (only listened days) must
    /// still render seven columns with zero days, and
    /// undated numeric bars map onto the week in
    /// order.
    private static func fillWeekBars(
        _ bars: [OfficialBarPoint], weekOffset: Int
    ) -> [OfficialBarPoint] {
        guard !bars.isEmpty else { return bars }
        let cal = shanghaiCalendar
        let today = cal.startOfDay(for: Date())
        let weekday = cal.component(.weekday, from: today)
        guard let sunday = cal.date(byAdding: .day, value: -(weekday - 1), to: today),
              let targetSunday = cal.date(byAdding: .day, value: weekOffset * 7, to: sunday) else {
            return bars
        }
        var byDay: [Date: OfficialBarPoint] = [:]
        for bar in bars {
            if let date = bar.date {
                byDay[cal.startOfDay(for: date)] = bar
            }
        }
        let undated = bars.filter { $0.date == nil }
        var filled: [OfficialBarPoint] = []
        for index in 0..<7 {
            guard let day = cal.date(byAdding: .day, value: index, to: targetSunday) else { continue }
            if let existing = byDay[day] {
                var point = existing
                point.isCurrent = day == today
                filled.append(point)
            } else if byDay.isEmpty, undated.indices.contains(index) {
                var point = undated[index]
                point.date = day
                point.label = OfficialReportFormat.weekdayShort(day)
                point.isCurrent = day == today
                filled.append(point)
            } else {
                filled.append(OfficialBarPoint(
                    id: "ne-week-fill-\(index)",
                    label: OfficialReportFormat.weekdayShort(day),
                    date: day, seconds: 0, count: nil,
                    isCurrent: day == today))
            }
        }
        return filled.isEmpty ? bars : filled
    }

    private static func parseNetEaseMonth(
        _ payload: [String: Any], monthDate: Date
    ) -> NetEaseOfficialMonth {
        var month = NetEaseOfficialMonth()
        month.monthDate = monthDate
        let cal = Calendar.current
        month.daysInMonth = cal.range(of: .day, in: .month, for: monthDate)?.count ?? 30
        month.periodLabel = "\(cal.component(.year, from: monthDate))年\(cal.component(.month, from: monthDate))月"
        month.totalSeconds = OfficialJSON.findDurationSeconds(
            in: payload,
            keys: ["totalDuration", "totalListenTime", "monthDuration",
                   "listenTime", "duration", "totalTime", "playTime"])
        month.dayBars = parseNetEaseBars(payload)
        if month.totalSeconds == nil {
            let sum = month.dayBars.compactMap(\.seconds).reduce(0, +)
            month.totalSeconds = month.dayBars.isEmpty ? nil : sum
        }
        month.listenedDays = OfficialJSON.findInt(
            in: payload, keys: ["listenDays", "listenedDays", "dayCount", "activeDays", "days"])
            ?? (month.dayBars.isEmpty ? nil : month.dayBars.filter { ($0.seconds ?? 0) > 0 }.count)
        month.percent = OfficialJSON.findDouble(
            in: payload,
            keys: ["exceedPercent", "surpassPercent", "beatPercent", "rankPercent",
                   "percent", "percentage", "proportion", "exceed", "surpass",
                   "exceedRate", "beatRate", "rankRate", "overPercent",
                   "defeatPercent", "winPercent", "percentile"])
        month.latestText = parseLatestText(payload)
        OfficialJSON.log(
            "网易云月报告字段命中",
            "totalSeconds=\(month.totalSeconds.map(String.init) ?? "无") bars=\(month.dayBars.count) percent=\(month.percent.map { String($0) } ?? "无") latest=\(month.latestText ?? "无") \(OfficialJSON.shapeSummary(payload))")
        return month
    }

    private static func parseLatestText(_ payload: [String: Any]) -> String? {
        if let text = OfficialJSON.findString(
            in: payload,
            keys: ["latestTime", "lastListenTime", "latestListenTime", "nightTime", "latest",
                   "latestPlayTime", "lastPlayTime", "nightPlayTime", "latestListen",
                   "lastestTime", "maxListenTime"]) {
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            if trimmed.count >= 4, trimmed.contains(":") {
                return String(trimmed.prefix(5))
            }
            if let date = OfficialReportDates.parse(trimmed) {
                return Formatters.clockTime(date)
            }
        }
        if let raw = OfficialJSON.findInt(
            in: payload,
            keys: ["latestTime", "lastListenTime", "latestListenTime", "latestTimestamp"]) {
            if raw > 1_000_000_000 {
                let seconds = raw > 1_000_000_000_000 ? TimeInterval(raw) / 1_000 : TimeInterval(raw)
                return Formatters.clockTime(Date(timeIntervalSince1970: seconds))
            }
        }
        let hour = OfficialJSON.findInt(in: payload, keys: ["latestHour", "lastHour", "nightHour"])
        let minute = OfficialJSON.findInt(in: payload, keys: ["latestMinute", "lastMinute", "nightMinute"])
        if let hour, let minute, (0...23).contains(hour), (0...59).contains(minute) {
            return String(format: "%02d:%02d", hour, minute)
        }
        return nil
    }

    private static func parseNetEaseBars(_ payload: [String: Any]) -> [OfficialBarPoint] {
        let arrays = OfficialJSON.dictArrays(in: payload)
        var best: [OfficialBarPoint] = []
        for array in arrays {
            var points: [OfficialBarPoint] = []
            for (index, entry) in array.enumerated() {
                let seconds = OfficialJSON.findDurationSeconds(
                    in: entry,
                    keys: ["listenTime", "duration", "playTime", "listenDuration",
                           "totalDuration", "seconds", "value", "minutes",
                           "playDuration", "listenMinutes", "totalPlayTime",
                           "playDurationSec", "durationSec", "listenSeconds"])
                let count = OfficialJSON.findInt(
                    in: entry, keys: ["songCount", "playCount", "count", "listenCnt",
                                      "songNum", "playSongCount"])
                let dateText = OfficialJSON.findString(
                    in: entry, keys: ["date", "day", "dateStr", "time", "name", "label"])
                let date = OfficialReportDates.parse(dateText)
                guard seconds != nil || count != nil || date != nil else { continue }
                points.append(OfficialBarPoint(
                    id: "ne-bar-\(index)-\(dateText ?? "")",
                    label: date.map { OfficialReportFormat.weekdayShort($0) } ?? "\(index + 1)",
                    date: date, seconds: seconds, count: count, isCurrent: false))
            }
            if points.count > best.count { best = points }
        }
        // fix216: bare numeric day lists and date-keyed
        // maps are invisible to dictArrays.
        if best.isEmpty {
            for numeric in OfficialJSON.numericArrays(in: payload)
            where numeric.values.count >= 2 {
                let isMinutes = numeric.key.contains("minute")
                let points = numeric.values.enumerated().map { index, raw in
                    OfficialBarPoint(
                        id: "ne-num-\(index)", label: "\(index + 1)",
                        date: nil,
                        seconds: min(max(isMinutes ? raw * 60 : raw, 0), 86_400),
                        count: nil, isCurrent: false)
                }
                if points.count > best.count { best = points }
            }
        }
        if best.isEmpty {
            best = OfficialJSON.dateKeyedPoints(in: payload)
        }
        let dated = best.filter { $0.date != nil }
        if dated.count == best.count, best.count > 1 {
            best.sort { ($0.date ?? .distantPast) < ($1.date ?? .distantPast) }
        }
        if !best.isEmpty {
            let today = Calendar.current.startOfDay(for: Date())
            var currentIndex = best.lastIndex(where: { point in
                guard let date = point.date else { return false }
                return Calendar.current.startOfDay(for: date) == today
            })
            if currentIndex == nil { currentIndex = best.indices.last }
            if let currentIndex { best[currentIndex].isCurrent = true }
        }
        return best
    }

    private static func parseNetEaseToday(
        _ payload: [String: Any]
    ) -> (tracks: [Track], count: Int?, seconds: Int?) {
        var tracks: [Track] = []
        var seen = Set<String>()
        for array in OfficialJSON.dictArrays(in: payload) {
            for entry in array {
                guard let track = parseNetEaseTrack(entry) else { continue }
                let key = "\(track.id)-\(track.name)-\(track.artistNames)"
                guard seen.insert(key).inserted else { continue }
                tracks.append(track.normalizedForLXPlayback())
            }
            if !tracks.isEmpty { break }
        }
        let count = OfficialJSON.findInt(
            in: payload, keys: ["songCount", "totalCount", "count", "total", "listenCnt"])
            ?? (tracks.isEmpty ? nil : tracks.count)
        let seconds = OfficialJSON.findDurationSeconds(
            in: payload, keys: ["todayDuration", "totalDuration", "listenTime", "duration"])
        OfficialJSON.log(
            "网易云今日收听字段命中",
            "tracks=\(tracks.count) count=\(count.map(String.init) ?? "无") seconds=\(seconds.map(String.init) ?? "无") \(OfficialJSON.shapeSummary(payload))")
        return (tracks, count, seconds)
    }

    private static func parseNetEaseTrack(_ entry: [String: Any]) -> Track? {
        let song = (entry["song"] as? [String: Any])
            ?? (entry["track"] as? [String: Any])
            ?? entry
        if let data = try? JSONSerialization.data(withJSONObject: song),
           let track = try? JSONDecoder().decode(Track.self, from: data),
           track.id > 0, !track.name.isEmpty {
            return track
        }
        guard let id = OfficialJSON.findInt(in: song, keys: ["songId", "id", "musicId"]),
              id > 0,
              let name = OfficialJSON.findString(in: song, keys: ["songName", "name", "title"]),
              !name.isEmpty else { return nil }
        var artists: [ArtistRef] = []
        if let artistName = OfficialJSON.findString(
            in: song, keys: ["artistName", "singerName", "artist", "singer"]) {
            artists = [ArtistRef(id: 0, name: artistName)]
        }
        let pic = OfficialJSON.findString(
            in: song, keys: ["picUrl", "cover", "albumPic", "pic", "img"])
        let durationMS = OfficialJSON.findInt(in: song, keys: ["dt", "durationMS", "durationMs"])
            ?? (OfficialJSON.findInt(in: song, keys: ["duration"]).map { $0 * 1_000 } ?? 0)
        return Track(
            id: id, name: name, artists: artists,
            album: AlbumRef(id: 0, name: "", picUrl: pic),
            durationMS: durationMS, source: "wy",
            sourceMetadata: ["songmid": String(id)])
    }

    private static func parseNetEaseYears(_ payload: [String: Any]) -> [NetEaseOfficialYearEntry] {
        var entries: [NetEaseOfficialYearEntry] = []
        for array in OfficialJSON.dictArrays(in: payload) {
            for entry in array {
                let yearText = OfficialJSON.findString(in: entry, keys: ["year", "date", "name"])
                let year = yearText.flatMap { Int($0.prefix(4)) }
                    ?? OfficialJSON.findInt(in: entry, keys: ["year"])
                guard let year, year >= 2000 else { continue }
                let seconds = OfficialJSON.findDurationSeconds(
                    in: entry,
                    keys: ["totalDuration", "listenTime", "duration", "totalTime", "playTime",
                           "yearDuration", "durationMinutes", "listenMinutes", "totalPlayTime"])
                let count = OfficialJSON.findInt(
                    in: entry, keys: ["songCount", "listenCnt", "count", "totalCount", "playCount",
                                      "songNum", "totalSongCount", "listenSongCount", "playSongCount"])
                entries.append(NetEaseOfficialYearEntry(year: year, seconds: seconds, count: count))
            }
            if !entries.isEmpty { break }
        }
        if entries.isEmpty {
            let currentYear = Calendar.current.component(.year, from: Date())
            let seconds = OfficialJSON.findDurationSeconds(
                in: payload,
                keys: ["totalDuration", "listenTime", "duration", "totalTime", "playTime"])
            let count = OfficialJSON.findInt(
                in: payload, keys: ["songCount", "listenCnt", "count", "totalCount"])
            if seconds != nil || count != nil {
                entries = [NetEaseOfficialYearEntry(year: currentYear, seconds: seconds, count: count)]
            }
        }
        var byYear: [Int: NetEaseOfficialYearEntry] = [:]
        for entry in entries { byYear[entry.year] = entry }
        let sorted = byYear.values.sorted { $0.year < $1.year }
        OfficialJSON.log(
            "网易云年度报告字段命中",
            "years=\(sorted.map { "\($0.year)=\($0.seconds.map(String.init) ?? "无")s/\($0.count.map(String.init) ?? "无")首" }.joined(separator: ",")) \(OfficialJSON.shapeSummary(payload))")
        return sorted
    }
}
