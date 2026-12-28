import Foundation

enum SystemRefreshErrorPolicy {
    static func shouldTreatAsRefreshedSystemState(_ error: Error) -> Bool {
        guard let pulseError = error as? PulseError else {
            return false
        }

        switch pulseError {
        case .invalidAuthFile:
            return true
        case .invalidSessionToken, .invalidUsageResponse, .workspaceListUnavailable:
            return false
        }
    }
}

struct RefreshThrottle: Error {
    let until: Date

    static func check(_ response: URLResponse, now: Date = Date()) throws {
        guard let http = response as? HTTPURLResponse, http.statusCode == 429 else { return }
        let raw = http.value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(in: .whitespaces) ?? ""
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        let interval = Double(raw) ?? formatter.date(from: raw)?.timeIntervalSince(now) ?? 120
        throw RefreshThrottle(until: now.addingTimeInterval(interval.isFinite ? max(1, interval) : 120))
    }
}

extension SystemAuthIdentity {
    func matchesCurrent(_ account: AccountSnapshot) -> Bool {
        let profile = normalizedSystemAuthProfileID(subject ?? email)
        let stored = normalizedSystemAuthProfileID(account.systemAuthProfileId)
        if let profile, let stored, profile != stored { return false }
        if let email, AccountIdentity.normalizedEmail(email) != AccountIdentity.normalizedEmail(account.email) {
            return false
        }
        let slot = AccountIdentity.trimmedWorkspaceID(accountId)?.lowercased()
        if let slot, slot != AccountIdentity.key(for: account).workspaceSlot { return false }
        return (profile != nil && profile == stored) || email != nil || slot != nil
    }
}

struct WorkspaceCooldowns {
    private var deadlines: [String: Date] = [:]

    mutating func deferRequests(_ id: String, until date: Date) {
        deadlines[id.lowercased()] = date
    }

    mutating func allows(_ id: String, now: Date = Date()) -> Bool {
        let key = id.lowercased()
        if let deadline = deadlines[key], deadline > now { return false }
        deadlines.removeValue(forKey: key)
        return true
    }
}
