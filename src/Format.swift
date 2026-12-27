import SwiftUI

private let fractionalISO8601Style = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
private let wholeSecondsISO8601Style = Date.ISO8601FormatStyle()

func parseISO8601Date(_ value: String) -> Date? {
    (try? fractionalISO8601Style.parse(value))
        ?? (try? wholeSecondsISO8601Style.parse(value))
}

func formatCountdown(_ value: String, now: Date = Date()) -> String {
    guard let date = parseISO8601Date(value) else {
        return "n/a"
    }

    let diff = Int(date.timeIntervalSince(now))

    if diff <= 0 {
        return "just reset"
    }

    let minutes = diff / 60
    let days = minutes / (24 * 60)
    let hours = (minutes % (24 * 60)) / 60
    let remainingMinutes = minutes % 60

    if days > 0 {
        return "\(days)d \(hours)h"
    }

    if hours > 0 {
        return "\(hours)h \(remainingMinutes)m"
    }

    return "\(remainingMinutes)m"
}

func formatRelative(_ value: String) -> String {
    guard let date = parseISO8601Date(value) else {
        return value
    }

    let formatter = RelativeDateTimeFormatter()
    formatter.unitsStyle = .abbreviated
    return formatter.localizedString(for: date, relativeTo: Date())
}

func clampPercentage(_ value: Double) -> Double {
    min(100, max(0, value))
}

func remainingPercentage(for window: UsageWindow) -> Int {
    Int(round(clampPercentage(100 - window.usedPercentage)))
}

func hasJustReset(_ window: UsageWindow, now: Date = Date()) -> Bool {
    guard let resetDate = parseISO8601Date(window.resetsAt) else {
        return false
    }

    return resetDate <= now
}

func displayRemainingPercentage(for window: UsageWindow, now: Date = Date()) -> Int {
    hasJustReset(window, now: now) ? 100 : remainingPercentage(for: window)
}

func percentageText(for window: UsageWindow, now: Date = Date()) -> String {
    guard window.available else {
        return "No seat"
    }

    return "\(displayRemainingPercentage(for: window, now: now))%"
}

func currentUsageDelta(for window: UsageWindow, now: Date = Date()) -> Int {
    guard window.available,
          !hasJustReset(window, now: now),
          !isFreshResetWindow(window, now: now)
    else {
        return 0
    }

    return displayRemainingPercentage(for: window, now: now)
        - Int(round(expectedRemainingPercentage(for: window, now: now)))
}

func usageHeadlineText(for window: UsageWindow, now: Date = Date()) -> String {
    guard window.available else {
        return percentageText(for: window, now: now)
    }

    return "\(percentageText(for: window, now: now))\(usageDeltaText(for: window, now: now) ?? "")"
}

func usageDeltaText(for window: UsageWindow, now: Date = Date()) -> String? {
    guard window.available,
          !hasJustReset(window, now: now),
          !isFreshResetWindow(window, now: now),
          displayRemainingPercentage(for: window, now: now) < 100
    else {
        return nil
    }

    let delta = currentUsageDelta(for: window, now: now)
    let signedDelta = delta > 0 ? "+\(delta)%" : "\(delta)%"
    return " (\(signedDelta))"
}

enum MenuBarPeriod: String {
    case fiveHours = "5h"
    case weekly = "Weekly"

    static let storageKey = "menuBarPeriod"
}

func menuBarUsageWindow(for account: AccountSnapshot, period: MenuBarPeriod) -> UsageWindow {
    if period == .weekly, let weekly = account.longHorizonWindow, weekly.available {
        return weekly
    }

    if let fiveHourWindow = account.fiveHourWindow,
       fiveHourWindow.available {
        return fiveHourWindow
    }

    return account.longHorizonWindow ?? UsageWindow.unavailable(scope: .longHorizon)
}

func primaryMenuBarAccount(from accounts: [AccountSnapshot], period: MenuBarPeriod) -> AccountSnapshot? {
    accounts
        .filter({ account in
            account.isCurrentSystemAccount == true
                && menuBarUsageWindow(for: account, period: period).available
        })
        .sorted(by: { left, right in
            let leftDate = parseISO8601Date(left.lastSyncedAt) ?? .distantPast
            let rightDate = parseISO8601Date(right.lastSyncedAt) ?? .distantPast
            return leftDate > rightDate
        })
        .first
}

func menuBarUsageText(from accounts: [AccountSnapshot], period: MenuBarPeriod = .fiveHours) -> String? {
    guard let account = primaryMenuBarAccount(from: accounts, period: period) else {
        return nil
    }

    return usageHeadlineText(for: menuBarUsageWindow(for: account, period: period))
}

func usageWindowResetText(for window: UsageWindow, now: Date = Date()) -> String {
    if hasJustReset(window, now: now) || isFreshResetWindow(window, now: now) {
        return "Fresh"
    }

    return "Resets in \(formatCountdown(window.resetsAt, now: now))"
}

func resetPaceText(for window: UsageWindow) -> String {
    guard window.available else {
        return "No usage access"
    }

    if hasJustReset(window) {
        return "Fresh"
    }

    if displayRemainingPercentage(for: window) == 0 {
        return "Used up • Resets in \(formatCountdown(window.resetsAt))"
    }

    let delta = currentExpectationDelta(for: window)
    let deltaText = delta > 0 ? "+\(delta)%" : "\(delta)%"
    return "\(deltaText) • Resets in \(formatCountdown(window.resetsAt))"
}

func resetCreditsSummaryText(for resetCredits: CodexResetCredits?) -> String? {
    guard let resetCredits else {
        return "Resets unavailable"
    }

    guard resetCredits.availableCount > 0 else {
        return "No resets available"
    }

    let availableText = resetCredits.availableCount == 1
        ? "1 reset available"
        : "\(resetCredits.availableCount) resets available"

    guard let nextExpiresAt = resetCredits.nextExpiresAt,
          let expiryDate = parseISO8601Date(nextExpiresAt),
          expiryDate > Date()
    else {
        return availableText
    }

    return "\(availableText) • next expires in \(formatCountdown(nextExpiresAt))"
}

func currentExpectationDelta(for window: UsageWindow) -> Int {
    displayRemainingPercentage(for: window) - Int(round(expectedRemainingPercentage(for: window)))
}

func displayWindowLabel(for window: UsageWindow) -> String {
    if let durationSeconds = window.durationSeconds, durationSeconds > 0 {
        let day = 24 * 60 * 60
        let hour = 60 * 60

        if durationSeconds == 7 * day {
            return "Weekly"
        }

        if durationSeconds.isMultiple(of: day) {
            return "\(durationSeconds / day)d"
        }

        if durationSeconds.isMultiple(of: hour) {
            return "\(durationSeconds / hour)h"
        }
    }

    let label = window.label.lowercased()

    if label.contains("30-day") || label.contains("30d") || label.contains("monthly") {
        return "30d"
    }

    if label.contains("week") {
        return "Weekly"
    }

    if label.contains("5-hour") || label.contains("5h") {
        return "5h"
    }

    return window.label
}

func isPersonalPlan(_ plan: String) -> Bool {
    let normalized = plan.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return normalized.contains("free")
        || normalized.contains("plus")
        || normalized.contains("pro")
        || normalized.contains("personal")
}

func isTeamPlan(_ plan: String) -> Bool {
    let normalized = plan.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return normalized.contains("team")
}

func normalizedWorkspaceLabel(_ workspaceLabel: String, plan: String) -> String {
    let trimmed = workspaceLabel.trimmingCharacters(in: .whitespacesAndNewlines)

    if trimmed.caseInsensitiveCompare("free") == .orderedSame {
        return "Personal"
    }

    if trimmed.isEmpty && isPersonalPlan(plan) {
        return "Personal"
    }

    return trimmed
}

func normalizedPlanLabel(_ plan: String, workspaceLabel: String) -> String {
    let trimmedPlan = plan.trimmingCharacters(in: .whitespacesAndNewlines)

    if workspaceLabel == "Personal" && isTeamPlan(trimmedPlan) {
        return "Codex Personal"
    }

    return trimmedPlan
}

func tierLabel(for plan: String) -> String {
    let normalized = plan.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

    if normalized.contains("team") {
        return "Team"
    }

    if normalized.contains("free") {
        return "Free"
    }

    if normalized.contains("plus") {
        return "Plus"
    }

    if normalized.contains("pro") {
        return "Pro"
    }

    if normalized.contains("personal") {
        return "Personal"
    }

    if normalized.hasPrefix("codex ") {
        return String(plan.dropFirst(6))
    }

    return plan
}

func accountTierText(for account: AccountSnapshot) -> String {
    let tier = tierLabel(for: account.plan)
    let workspace = normalizedWorkspaceLabel(account.workspaceLabel, plan: account.plan)

    if workspace == "Ambient ~/.codex session" {
        return tier
    }

    if workspace == "Personal" {
        return tier
    }

    if tier == "Team" && !workspace.isEmpty {
        return "Team \(workspace)"
    }

    return workspace.isEmpty ? tier : workspace
}

func compactAccountTag(for account: AccountSnapshot) -> String? {
    accountTierText(for: account)
}

func resetCreditsCountText(for resetCredits: CodexResetCredits?) -> String {
    guard let resetCredits else {
        return "Resets unavailable"
    }

    switch resetCredits.availableCount {
    case ...0:
        return "No resets available"
    case 1:
        return "1 reset available"
    default:
        return "\(resetCredits.availableCount) resets available"
    }
}

func resetCreditsExpiryText(
    for resetCredits: CodexResetCredits?,
    now: Date = Date()
) -> String? {
    guard let resetCredits,
          resetCredits.availableCount > 0,
          let nextExpiresAt = resetCredits.nextExpiresAt,
          let expiryDate = parseISO8601Date(nextExpiresAt),
          expiryDate > now
    else {
        return nil
    }

    return "Next reset expires in \(formatCountdown(nextExpiresAt, now: now))"
}

func windowDuration(for window: UsageWindow) -> TimeInterval? {
    if let durationSeconds = window.durationSeconds, durationSeconds > 0 {
        return TimeInterval(durationSeconds)
    }

    let label = window.label.lowercased()

    if label.contains("30-day") || label.contains("30d") || label.contains("monthly") {
        return 30 * 24 * 60 * 60
    }

    if label.contains("week") {
        return 7 * 24 * 60 * 60
    }

    if label.contains("5-hour") || label.contains("5h") {
        return 5 * 60 * 60
    }

    return nil
}

func expectedRemainingPercentage(for window: UsageWindow, now: Date = Date()) -> Double {
    guard window.available,
          let duration = windowDuration(for: window),
          let resetDate = parseISO8601Date(window.resetsAt)
    else {
        return 0
    }

    return expectedRemainingPercentage(resetDate: resetDate, duration: duration, now: now)
}

private func expectedRemainingPercentage(resetDate: Date, duration: TimeInterval, now: Date) -> Double {
    let startDate = resetDate.addingTimeInterval(-duration)
    let elapsed = now.timeIntervalSince(startDate)
    return clampPercentage(100 - ((elapsed / duration) * 100))
}

func isFreshResetWindow(_ window: UsageWindow, now: Date = Date()) -> Bool {
    guard window.available,
          window.usedMinutes == 0,
          remainingPercentage(for: window) == 100,
          let resetDate = parseISO8601Date(window.resetsAt)
    else {
        return false
    }

    return resetDate <= now
}

func isUsageWindowLocked(_ window: UsageWindow) -> Bool {
    window.available && remainingPercentage(for: window) == 0 && !hasJustReset(window)
}

func isAccountUsageLocked(_ account: AccountSnapshot) -> Bool {
    isUsageWindowLocked(account.primaryUsageWindow)
        || account.fiveHourWindow.map { isUsageWindowLocked($0) } == true
}

func shouldShowShortHorizonLock(for account: AccountSnapshot) -> Bool {
    guard let fiveHourWindow = account.fiveHourWindow else {
        return false
    }

    return isUsageWindowLocked(fiveHourWindow)
        && displayRemainingPercentage(for: account.primaryUsageWindow) > 0
}

private struct HeadroomKey {
    let index: Int
    let remaining: Int
    let resetDate: Date?
    let duration: TimeInterval?

    init(index: Int, account: AccountSnapshot) {
        self.index = index
        let window = account.primaryUsageWindow
        remaining = remainingPercentage(for: window)
        resetDate = parseISO8601Date(window.resetsAt)
        duration = window.available ? windowDuration(for: window) : nil
    }

    func current(at now: Date) -> Int {
        resetDate.map { $0 <= now } == true ? 100 : remaining
    }

    func delta(clock: () -> Date) -> Int {
        // Match currentExpectationDelta's separate reads even if a reset occurs between them.
        let current = current(at: clock())
        let now = clock()
        guard let resetDate, let duration else { return current }
        let expected = expectedRemainingPercentage(resetDate: resetDate, duration: duration, now: now)
        return current - Int(round(expected))
    }
}

func sortedAccountsByHeadroom(
    _ accounts: [AccountSnapshot],
    clock: () -> Date = { Date() },
    displayName: (AccountSnapshot) -> String
) -> [AccountSnapshot] {
    guard accounts.count > 1 else { return accounts }

    var names: [Int: String] = [:]
    func name(at index: Int) -> String {
        if let name = names[index] { return name }
        let name = displayName(accounts[index])
        names[index] = name
        return name
    }

    var keys = accounts.indices.map { HeadroomKey(index: $0, account: accounts[$0]) }
    keys.sort { left, right in
        let leftCurrent = left.current(at: clock())
        let rightCurrent = right.current(at: clock())
        if (leftCurrent == 100) != (rightCurrent == 100) {
            return leftCurrent == 100
        }
        if leftCurrent == 100 && rightCurrent == 100 {
            let leftPaid = !isPersonalPlan(accounts[left.index].plan)
            let rightPaid = !isPersonalPlan(accounts[right.index].plan)
            if leftPaid != rightPaid { return leftPaid }
        }
        if (leftCurrent == 0) != (rightCurrent == 0) {
            return leftCurrent != 0
        }
        let leftDelta = left.delta(clock: clock)
        let rightDelta = right.delta(clock: clock)
        if leftDelta != rightDelta {
            return leftDelta > rightDelta
        }
        if leftCurrent != rightCurrent {
            return leftCurrent > rightCurrent
        }

        switch (left.resetDate, right.resetDate) {
        case let (leftDate?, rightDate?) where leftDate != rightDate:
            return leftDate < rightDate
        case (_?, nil):
            return true
        case (nil, _?):
            return false
        default:
            return name(at: left.index).localizedCaseInsensitiveCompare(name(at: right.index)) == .orderedAscending
        }
    }
    return keys.map { accounts[$0.index] }
}

extension Color {
    init(hex: String) {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&int)
        let red = Double((int >> 16) & 0xFF) / 255
        let green = Double((int >> 8) & 0xFF) / 255
        let blue = Double(int & 0xFF) / 255
        self.init(red: red, green: green, blue: blue)
    }
}
