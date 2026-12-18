import Foundation

enum OpenAIDashboardParser {
    private static let maximumStatusLineLength = 140
    private static let fiveHourTitle = "5-hour"
    /// Rate-limit windows shorter than a day are the rolling 5-hour limit; longer ones are weekly.
    private static let weeklyWindowMinimumSeconds: Double = 86_400

    /// Codex analytics reports capacity remaining; AIMeter displays usage consumed.
    private static func usedPercent(fromReportedRemaining reported: Double) -> Double {
        min(max(100 - reported, 0), 100)
    }

    private static func usageMetric(title: String, reportedRemainingPercent: Double) -> UsageMetric {
        let used = usedPercent(fromReportedRemaining: reportedRemainingPercent)
        return UsageMetric(
            title: title,
            value: DisplayFormatting.percent(used),
            percent: used
        )
    }

    enum ParseResult: Equatable {
        case usage(ProviderUsageSnapshot)
        case authRequired
        case noMatch
    }

    static func parseDOMText(_ text: String, sourceURL: String) -> ParseResult {
        parseText(text, sourceURL: sourceURL, allowAuthDetection: true)
    }

    static func parseResponseBody(_ body: String, sourceURL: String) -> ParseResult {
        guard OpenAIURLValidator.isAllowedOpenAIURLString(sourceURL) else {
            return .noMatch
        }

        let trimmedBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedBody.isEmpty else {
            return .noMatch
        }

        if
            let data = trimmedBody.data(using: .utf8),
            let object = try? JSONSerialization.jsonObject(with: data)
        {
            if let snapshot = snapshotFromJSONObject(object) {
                return .usage(snapshot)
            }

            let leafText = DashboardParserSupport.jsonLeafStrings(from: object).joined(separator: "\n")
            return parseText(
                leafText,
                sourceURL: sourceURL,
                allowAuthDetection: false,
                requireUsagePercent: true
            )
        }

        return parseText(
            DashboardParserSupport.stripHTML(from: trimmedBody),
            sourceURL: sourceURL,
            allowAuthDetection: false,
            requireUsagePercent: true
        )
    }

    static func signedInSnapshot() -> ProviderUsageSnapshot {
        ProviderUsageSnapshot(
            provider: .openai,
            planLabel: "OpenAI",
            primaryMetric: UsageMetric(title: "Status", value: "Signed in"),
            secondaryMetrics: [],
            fetchedAt: Date(),
            connectionState: .connected
        )
    }

    private static func parseText(
        _ text: String,
        sourceURL: String,
        allowAuthDetection: Bool,
        requireUsagePercent: Bool = false
    ) -> ParseResult {
        guard OpenAIURLValidator.isAllowedOpenAIURLString(sourceURL) else {
            return .noMatch
        }

        let normalized = DashboardParserSupport.normalizeWhitespace(text)
        guard !normalized.isEmpty else {
            return .noMatch
        }

        if allowAuthDetection && looksLikeAuthPage(normalized) {
            return .authRequired
        }

        if
            allowAuthDetection,
            !OpenAIURLValidator.isAnalyticsURLString(sourceURL),
            let signedInSnapshot = signedInAppSnapshot(from: normalized)
        {
            return .usage(signedInSnapshot)
        }

        return parseUsageText(text, sourceURL: sourceURL, requireUsagePercent: requireUsagePercent)
    }

    private static func parseUsageText(_ text: String, sourceURL: String, requireUsagePercent: Bool) -> ParseResult {
        let lines = DashboardParserSupport.normalizedLines(from: text)
        let lowercased = text.lowercased()

        guard
            lowercased.contains("codex")
                || lowercased.contains("chatgpt")
                || lowercased.contains("usage")
                || lowercased.contains("limit")
                || lowercased.contains("credits")
        else {
            return .noMatch
        }

        let planLabel = planLabel(from: lines, text: text)
        let usageMetrics = usageMetrics(from: lines, sourceURL: sourceURL)
        let fiveHourMetric = usageMetrics.first {
            $0.percent != nil && $0.title.caseInsensitiveCompare(fiveHourTitle) == .orderedSame
        }
        let weeklyMetric = usageMetrics.first { $0.title.caseInsensitiveCompare("Weekly") == .orderedSame }
        let primaryMetric = fiveHourMetric
            ?? weeklyMetric
            ?? usageMetrics.first { $0.percent != nil }
            ?? primaryMetricFromText(text)
        let usagePercent = primaryMetric?.percent

        guard usagePercent != nil || !usageMetrics.isEmpty || hasCreditsMetric(in: lines) else {
            return .noMatch
        }

        if requireUsagePercent && usagePercent == nil && weeklyMetric == nil && fiveHourMetric == nil {
            return .noMatch
        }

        let resolvedPrimary: UsageMetric
        if let primaryMetric {
            resolvedPrimary = primaryMetric
        } else if let reported = reportedRemainingPercent(from: text) {
            resolvedPrimary = usageMetric(title: "Weekly", reportedRemainingPercent: reported)
        } else {
            resolvedPrimary = UsageMetric(title: "Weekly", value: "Available")
        }

        let secondaryMetrics = usageMetrics
            .filter { $0.title.caseInsensitiveCompare(resolvedPrimary.title) != .orderedSame }
            .removingDuplicateMetrics()

        return .usage(
            ProviderUsageSnapshot(
                provider: .openai,
                planLabel: planLabel,
                primaryMetric: resolvedPrimary,
                secondaryMetrics: secondaryMetrics,
                fetchedAt: Date(),
                connectionState: .connected
            )
        )
    }

    private static func primaryMetricFromText(_ text: String) -> UsageMetric? {
        if let reported = reportedRemainingPercent(from: text, near: "5-hour")
            ?? reportedRemainingPercent(from: text, near: "5 hour")
        {
            return usageMetric(title: fiveHourTitle, reportedRemainingPercent: reported)
        }

        if let reported = reportedRemainingPercent(from: text, near: "weekly") {
            return usageMetric(title: "Weekly", reportedRemainingPercent: reported)
        }

        return nil
    }

    private static func usageMetrics(from lines: [String], sourceURL: String) -> [UsageMetric] {
        var metrics: [UsageMetric] = []

        for (index, line) in lines.enumerated() {
            if let creditsMetric = creditsMetric(at: index, in: lines) {
                metrics.append(creditsMetric)
                continue
            }

            guard let reported = reportedRemainingPercent(in: line, at: index, in: lines) else {
                continue
            }

            let title = titleForUsageMetric(before: index, in: lines)
            let resetLine = resetLineForUsageMetric(near: index, in: lines)
            metrics.append(usageMetric(title: title, reportedRemainingPercent: reported))
            if let resetLine {
                metrics.append(UsageMetric(title: resetMetricTitle(for: title), value: resetLine))
            }
        }

        if !OpenAIURLValidator.isAnalyticsURLString(sourceURL) {
            return metrics.removingDuplicateMetrics()
        }

        return metrics
            .normalizedAnalyticsMetrics()
            .removingDuplicateMetrics()
    }

    private static func creditsMetric(at index: Int, in lines: [String]) -> UsageMetric? {
        let line = lines[index]
        let lowercased = line.lowercased()
        guard lowercased.contains("credit") else {
            return nil
        }

        if let value = creditValue(in: line) {
            return UsageMetric(title: "Credits", value: value)
        }

        let lowerBound = max(0, index - 3)
        let upperBound = min(lines.count - 1, index + 3)
        for candidateIndex in lowerBound...upperBound where candidateIndex != index {
            if let value = creditValue(in: lines[candidateIndex]) {
                return UsageMetric(title: "Credits", value: value)
            }
        }

        return nil
    }

    private static func creditValue(in line: String) -> String? {
        if let amount = DashboardParserSupport.firstMatch(
            in: line,
            pattern: #"(?i)\$\s*(\d+(?:\.\d{2})?)\s*(?:remaining|left|balance)?"#
        ) {
            return "$\(amount)"
        }

        if let percent = DashboardParserSupport.firstMatch(
            in: line,
            pattern: #"(?i)(\d{1,3}(?:\.\d+)?)\s*%\s*(?:used|remaining|left)"#
        ), line.lowercased().contains("credit"), let reported = Double(percent) {
            return DisplayFormatting.percent(usedPercent(fromReportedRemaining: reported))
        }

        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased() == "credits" {
            return nil
        }

        if line.lowercased().contains("credit") && !line.contains("%") {
            return DashboardParserSupport.normalizeWhitespace(line)
        }

        return nil
    }

    private static func hasCreditsMetric(in lines: [String]) -> Bool {
        lines.contains { $0.lowercased().contains("credit") }
    }

    /// Parses the remaining-capacity percentage shown on Codex analytics (not usage used).
    private static func reportedRemainingPercent(in line: String, at index: Int, in lines: [String]) -> Double? {
        if let value = DashboardParserSupport.firstMatch(
            in: line,
            pattern: #"(?i)(\d{1,3}(?:\.\d+)?)\s*%\s*(?:remaining|left)"#
        ) {
            return Double(value).map { min(max($0, 0), 100) }
        }

        if let value = DashboardParserSupport.firstMatch(
            in: line,
            pattern: #"(?i)(\d{1,3}(?:\.\d+)?)\s*%\s*(?:used|usage)"#
        ) {
            return Double(value).map { min(max($0, 0), 100) }
        }

        guard let bareValue = DashboardParserSupport.firstMatch(
            in: line,
            pattern: #"^\s*(\d{1,3}(?:\.\d+)?)\s*%\s*$"#
        ) else {
            return nil
        }

        guard isNearUsageMetricContext(index: index, in: lines) else {
            return nil
        }

        return Double(bareValue).map { min(max($0, 0), 100) }
    }

    private static func isNearUsageMetricContext(index: Int, in lines: [String]) -> Bool {
        let lowerBound = max(0, index - 8)
        let upperBound = min(lines.count - 1, index + 4)
        for candidateIndex in lowerBound...upperBound {
            let lowercased = lines[candidateIndex].lowercased()
            if lowercased.contains("usage limit")
                || lowercased.contains("5-hour")
                || lowercased.contains("5 hour")
                || lowercased.contains("weekly")
                || lowercased.contains("codex")
            {
                return true
            }
        }
        return false
    }

    private static func titleForUsageMetric(before index: Int, in lines: [String]) -> String {
        let lowerBound = max(0, index - 10)
        for candidateIndex in stride(from: index - 1, through: lowerBound, by: -1) {
            if let knownTitle = knownUsageMetricTitle(from: lines[candidateIndex]) {
                return knownTitle
            }
        }

        return "Usage"
    }

    private static func knownUsageMetricTitle(from line: String) -> String? {
        let lowercased = line.lowercased()
        if lowercased.contains("5-hour") || lowercased.contains("5 hour") {
            return fiveHourTitle
        }
        if lowercased.contains("weekly") {
            return "Weekly"
        }
        if lowercased.contains("credit") {
            return "Credits"
        }
        return nil
    }

    private static func resetLineForUsageMetric(near index: Int, in lines: [String]) -> String? {
        let lowerBound = max(0, index - 6)
        let upperBound = min(lines.count - 1, index + 4)

        if index + 1 <= upperBound {
            for candidateIndex in (index + 1)...upperBound {
                let line = lines[candidateIndex]
                if isResetLine(line) {
                    return line
                }
            }
        }

        for candidateIndex in stride(from: index - 1, through: lowerBound, by: -1) {
            let line = lines[candidateIndex]
            if isResetLine(line), !crossesOtherUsageSection(from: candidateIndex, to: index, in: lines) {
                return line
            }
        }

        return nil
    }

    private static func crossesOtherUsageSection(from startIndex: Int, to endIndex: Int, in lines: [String]) -> Bool {
        let range = min(startIndex, endIndex)...max(startIndex, endIndex)
        for candidateIndex in range {
            if knownUsageMetricTitle(from: lines[candidateIndex]) != nil {
                return true
            }
        }
        return false
    }

    private static func resetMetricTitle(for title: String) -> String {
        "\(title) reset"
    }

    private static func isResetLine(_ line: String) -> Bool {
        guard isReasonableStatusLine(line) else {
            return false
        }

        let lowercased = line.lowercased()
        return lowercased.contains("reset") || lowercased.contains("resets")
    }

    private static func isReasonableStatusLine(_ line: String) -> Bool {
        !line.isEmpty && line.count <= maximumStatusLineLength
    }

    private static func reportedRemainingPercent(from text: String, near keyword: String) -> Double? {
        guard let range = text.range(of: keyword, options: .caseInsensitive) else {
            return nil
        }

        let start = text.index(range.lowerBound, offsetBy: -120, limitedBy: text.startIndex) ?? text.startIndex
        let end = text.index(range.upperBound, offsetBy: 220, limitedBy: text.endIndex) ?? text.endIndex
        let window = String(text[start..<end])
        return reportedRemainingPercent(from: window)
    }

    private static func reportedRemainingPercent(from text: String) -> Double? {
        if let remaining = percent(in: text, pattern: #"(?i)(\d{1,3}(?:\.\d+)?)\s*%\s*(?:remaining|left)"#) {
            return remaining
        }

        if let reported = percent(in: text, pattern: #"(?i)(?:usage|used|limit)[^%\n]{0,80}?(\d{1,3}(?:\.\d+)?)\s*%"#) {
            return reported
        }

        return nil
    }

    private static func percent(in text: String, pattern: String) -> Double? {
        guard let value = DashboardParserSupport.firstMatch(in: text, pattern: pattern) else {
            return nil
        }
        return Double(value).map { min(max($0, 0), 100) }
    }

    private static func planLabel(from lines: [String], text: String) -> String {
        for line in lines {
            if let label = planLabel(from: line) {
                return label
            }
        }

        if text.localizedCaseInsensitiveContains("chatgpt plus") {
            return "ChatGPT Plus"
        }

        return "OpenAI"
    }

    private static func planLabel(from line: String) -> String? {
        let patterns = [
            ("ChatGPT Plus", #"(?i)chatgpt\s+plus"#),
            ("ChatGPT Pro", #"(?i)chatgpt\s+pro"#),
            ("ChatGPT Go", #"(?i)chatgpt\s+go"#),
            ("ChatGPT Free", #"(?i)chatgpt\s+free"#),
            ("ChatGPT Business", #"(?i)chatgpt\s+business"#),
            ("ChatGPT Enterprise", #"(?i)chatgpt\s+enterprise"#)
        ]

        for (label, pattern) in patterns {
            if line.range(of: pattern, options: .regularExpression) != nil {
                return label
            }
        }

        return nil
    }

    private static func signedInAppSnapshot(from text: String) -> ProviderUsageSnapshot? {
        let lowercased = text.lowercased()
        guard
            lowercased.contains("chatgpt")
                || lowercased.contains("codex")
                || lowercased.contains("new chat")
        else {
            return nil
        }

        if looksLikeAuthPage(text) {
            return nil
        }

        return signedInSnapshot()
    }

    private static func snapshotFromJSONObject(_ object: Any) -> ProviderUsageSnapshot? {
        if let snapshot = snapshotFromRateLimitPayload(object) {
            return snapshot
        }

        let leaves = DashboardParserSupport.numericLeaves(from: object)
        let weeklyPercent = percentFromJSONLeaves(leaves, keywords: ["week"])
        let fiveHourPercent = percentFromJSONLeaves(leaves, keywords: ["five", "hour"])
        let leafText = DashboardParserSupport.jsonLeafStrings(from: object).joined(separator: "\n")
        let planLabel = planLabel(from: DashboardParserSupport.normalizedLines(from: leafText), text: leafText)

        guard weeklyPercent != nil || fiveHourPercent != nil else {
            return nil
        }

        let primaryMetric: UsageMetric
        var secondaryMetrics: [UsageMetric] = []
        if let fiveHourPercent {
            primaryMetric = usageMetric(title: fiveHourTitle, reportedRemainingPercent: fiveHourPercent)
            if let weeklyPercent {
                secondaryMetrics.append(usageMetric(title: "Weekly", reportedRemainingPercent: weeklyPercent))
            }
        } else {
            primaryMetric = usageMetric(title: "Weekly", reportedRemainingPercent: weeklyPercent!)
        }

        if leafText.localizedCaseInsensitiveContains("credit") {
            if let creditValue = DashboardParserSupport.firstMatch(
                in: leafText,
                pattern: #"(?i)\$\s*(\d+(?:\.\d{2})?)"#
            ) {
                secondaryMetrics.append(UsageMetric(title: "Credits", value: "$\(creditValue)"))
            }
        }

        return ProviderUsageSnapshot(
            provider: .openai,
            planLabel: planLabel,
            primaryMetric: primaryMetric,
            secondaryMetrics: secondaryMetrics,
            fetchedAt: Date(),
            connectionState: .connected
        )
    }

    private static func snapshotFromRateLimitPayload(_ object: Any) -> ProviderUsageSnapshot? {
        guard
            let root = object as? [String: Any],
            let rateLimit = (root["rate_limit"] as? [String: Any])
                ?? (root["rateLimit"] as? [String: Any])
        else {
            return nil
        }

        let primaryWindow = (rateLimit["primary_window"] as? [String: Any])
            ?? (rateLimit["primaryWindow"] as? [String: Any])
        let secondaryWindow = (rateLimit["secondary_window"] as? [String: Any])
            ?? (rateLimit["secondaryWindow"] as? [String: Any])
        let windows = classifyRateLimitWindows(primary: primaryWindow, secondary: secondaryWindow)

        let fiveHourMetric = windows.fiveHour.flatMap { rateLimitUsageMetric(from: $0, title: fiveHourTitle) }
        let weeklyMetric = windows.weekly.flatMap { rateLimitUsageMetric(from: $0, title: "Weekly") }

        guard let primaryMetric = fiveHourMetric ?? weeklyMetric else {
            return nil
        }

        var secondaryMetrics: [UsageMetric] = []
        if fiveHourMetric != nil, let window = windows.fiveHour,
           let resetMetric = resetMetric(from: window, title: "\(fiveHourTitle) reset")
        {
            secondaryMetrics.append(resetMetric)
        }
        if fiveHourMetric != nil, let weeklyMetric {
            secondaryMetrics.append(weeklyMetric)
        }
        if weeklyMetric != nil, let window = windows.weekly,
           let resetMetric = resetMetric(from: window, title: "Weekly reset")
        {
            secondaryMetrics.append(resetMetric)
        }
        if let creditsMetric = creditsMetric(from: root["credits"]) {
            secondaryMetrics.append(creditsMetric)
        }

        return ProviderUsageSnapshot(
            provider: .openai,
            planLabel: rateLimitPlanLabel(from: root),
            primaryMetric: primaryMetric,
            secondaryMetrics: secondaryMetrics,
            fetchedAt: Date(),
            connectionState: .connected
        )
    }

    /// Sorts the `wham/usage` windows into the rolling 5-hour and weekly limits by their length.
    /// Without lengths, two windows follow the Codex convention (primary = 5-hour, secondary = weekly),
    /// and a lone window is treated as weekly.
    private static func classifyRateLimitWindows(
        primary: [String: Any]?,
        secondary: [String: Any]?
    ) -> (fiveHour: [String: Any]?, weekly: [String: Any]?) {
        var fiveHour: [String: Any]?
        var weekly: [String: Any]?
        var unclassified: [[String: Any]] = []

        for window in [primary, secondary].compactMap({ $0 }) {
            switch windowDurationSeconds(window) {
            case .some(let duration) where duration >= weeklyWindowMinimumSeconds:
                weekly = weekly ?? window
            case .some:
                fiveHour = fiveHour ?? window
            case .none:
                unclassified.append(window)
            }
        }

        if unclassified.count == 2, fiveHour == nil, weekly == nil {
            return (unclassified[0], unclassified[1])
        }

        for window in unclassified {
            if weekly == nil {
                weekly = window
            } else if fiveHour == nil {
                fiveHour = window
            }
        }

        return (fiveHour, weekly)
    }

    private static func windowDurationSeconds(_ window: [String: Any]) -> Double? {
        numericValue(
            window["limit_window_seconds"]
                ?? window["window_duration_seconds"]
                ?? window["windowDurationSecs"]
        )
    }

    private static func rateLimitUsageMetric(from window: [String: Any], title: String) -> UsageMetric? {
        guard let usedPercent = usedPercent(from: window["used_percent"] ?? window["usedPercent"]) else {
            return nil
        }

        return UsageMetric(
            title: title,
            value: DisplayFormatting.percent(usedPercent),
            percent: usedPercent
        )
    }

    private static func usedPercent(from value: Any?) -> Double? {
        let number: Double?
        if let value = value as? NSNumber {
            number = value.doubleValue
        } else if let value = value as? String {
            number = Double(value.trimmingCharacters(in: .whitespacesAndNewlines))
        } else {
            number = nil
        }

        guard let number, number.isFinite else {
            return nil
        }

        return min(max(number, 0), 100)
    }

    private static func resetMetric(
        from window: [String: Any],
        title: String
    ) -> UsageMetric? {
        guard let date = resetDate(from: window) else {
            return nil
        }

        return UsageMetric(
            title: title,
            value: DisplayFormatting.resetDateDisplay(from: date)
        )
    }

    private static func resetDate(from window: [String: Any]) -> Date? {
        if let timestamp = numericValue(
            window["reset_at"]
                ?? window["resetAt"]
        ) {
            return date(fromUnixTimestamp: timestamp)
        }

        if let timestamp = (window["reset_at"] as? String)
            ?? (window["resetAt"] as? String),
           let numericTimestamp = Double(timestamp)
        {
            return date(fromUnixTimestamp: numericTimestamp)
        }

        if let resetAfter = numericValue(
            window["reset_after_seconds"]
                ?? window["resetAfterSeconds"]
        ) {
            return Date().addingTimeInterval(max(resetAfter, 0))
        }

        return nil
    }

    private static func date(fromUnixTimestamp timestamp: Double) -> Date? {
        guard timestamp.isFinite, timestamp > 0 else {
            return nil
        }

        let seconds = timestamp > 10_000_000_000 ? timestamp / 1_000 : timestamp
        return Date(timeIntervalSince1970: seconds)
    }

    private static func numericValue(_ value: Any?) -> Double? {
        if let value = value as? NSNumber {
            return value.doubleValue
        }

        if let value = value as? String {
            return Double(value.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        return nil
    }

    private static func creditsMetric(from value: Any?) -> UsageMetric? {
        guard let credits = value as? [String: Any] else {
            return nil
        }

        for key in ["balance", "remaining", "amount"] {
            if let string = credits[key] as? String {
                let normalized = DashboardParserSupport.normalizeWhitespace(string)
                if !normalized.isEmpty {
                    return UsageMetric(title: "Credits", value: normalized)
                }
            }

            if let number = numericValue(credits[key]) {
                return UsageMetric(
                    title: "Credits",
                    value: String(format: "$%.2f", number)
                )
            }
        }

        return nil
    }

    private static func rateLimitPlanLabel(from root: [String: Any]) -> String {
        if let planType = root["plan_type"] as? String ?? root["planType"] as? String {
            let normalized = planType.lowercased()
            if normalized.contains("plus") {
                return "ChatGPT Plus"
            }
            if normalized.contains("pro") {
                return "ChatGPT Pro"
            }
            if normalized.contains("team") {
                return "ChatGPT Team"
            }
            if normalized.contains("business") {
                return "ChatGPT Business"
            }
            if normalized.contains("enterprise") {
                return "ChatGPT Enterprise"
            }
        }

        let leafText = DashboardParserSupport.jsonLeafStrings(from: root).joined(separator: "\n")
        return planLabel(
            from: DashboardParserSupport.normalizedLines(from: leafText),
            text: leafText
        )
    }

    private static func percentFromJSONLeaves(
        _ leaves: [(path: [String], value: Double)],
        keywords: [String]
    ) -> Double? {
        for leaf in leaves {
            let pathLowercased = leaf.path.map { $0.lowercased() }
            guard keywords.allSatisfy({ keyword in
                pathLowercased.contains(where: { $0.contains(keyword) })
            }) else {
                continue
            }

            if DashboardParserSupport.looksLikePercentPath(leaf.path) || leaf.value <= 100 {
                return DashboardParserSupport.normalizePercent(leaf.value)
            }
        }

        return nil
    }

    private static func looksLikeAuthPage(_ text: String) -> Bool {
        let lowercased = text.lowercased()
        return lowercased.contains("log in")
            || lowercased.contains("login")
            || lowercased.contains("sign up")
            || lowercased.contains("sign in")
            || lowercased.contains("create your account")
            || lowercased.contains("continue with google")
            || lowercased.contains("continue with apple")
            || lowercased.contains("continue with microsoft")
    }
}

private extension Array where Element == UsageMetric {
    func removingDuplicateMetrics() -> [UsageMetric] {
        var seen: Set<String> = []
        return filter { metric in
            let key = "\(metric.title.lowercased())|\(metric.value.lowercased())"
            return seen.insert(key).inserted
        }
    }

    func normalizedAnalyticsMetrics() -> [UsageMetric] {
        var result: [UsageMetric] = []
        var hasWeekly = false

        for metric in self {
            switch metric.title.lowercased() {
            case "weekly", "usage":
                if !hasWeekly, metric.percent != nil {
                    result.append(
                        UsageMetric(
                            title: "Weekly",
                            value: metric.value,
                            percent: metric.percent
                        )
                    )
                    hasWeekly = true
                } else if metric.title.caseInsensitiveCompare("Weekly") == .orderedSame {
                    hasWeekly = true
                    result.append(metric)
                } else {
                    result.append(metric)
                }
            default:
                result.append(metric)
            }
        }

        let percentMetrics = filter { $0.percent != nil }
        if !hasWeekly,
           let first = percentMetrics.first,
           first.title.caseInsensitiveCompare("Usage") == .orderedSame
        {
            result.insert(
                UsageMetric(title: "Weekly", value: first.value, percent: first.percent),
                at: 0
            )
        }

        return result
    }
}
