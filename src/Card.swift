import AppKit
import SwiftUI

private let accountCardHeight: CGFloat = 80
private let accountCardCornerRadius: CGFloat = 16


struct UsageSurfaceView<Content: View>: View {
    let window: UsageWindow
    let isLocked: Bool
    let isActive: Bool
    let isHovered: Bool
    let topCornerRadius: CGFloat
    let bottomCornerRadius: CGFloat
    let contentInsets: EdgeInsets
    @ViewBuilder let content: Content

    init(
        window: UsageWindow,
        isLocked: Bool,
        isActive: Bool,
        isHovered: Bool = false,
        topCornerRadius: CGFloat,
        bottomCornerRadius: CGFloat,
        contentInsets: EdgeInsets,
        @ViewBuilder content: () -> Content
    ) {
        self.window = window
        self.isLocked = isLocked
        self.isActive = isActive
        self.isHovered = isHovered
        self.topCornerRadius = topCornerRadius
        self.bottomCornerRadius = bottomCornerRadius
        self.contentInsets = contentInsets
        self.content = content()
    }

    private var currentFraction: CGFloat {
        CGFloat(Double(displayRemainingPercentage(for: window)) / 100)
    }

    private var expectedFraction: CGFloat {
        CGFloat(expectedRemainingPercentage(for: window) / 100)
    }

    private var showsExpectedOverlay: Bool {
        expectedRemainingPercentage(for: window) < Double(displayRemainingPercentage(for: window))
    }

    private var surfaceShape: UnevenRoundedRectangle {
        UnevenRoundedRectangle(
            topLeadingRadius: topCornerRadius,
            bottomLeadingRadius: bottomCornerRadius,
            bottomTrailingRadius: bottomCornerRadius,
            topTrailingRadius: topCornerRadius,
            style: .continuous
        )
    }

    private var tintedFill: some View {
        Group {
            if isLocked {
                LinearGradient(
                    colors: [
                        Color.white.opacity(0.12),
                        Color.white.opacity(0.07),
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            } else {
                LinearGradient(
                    colors: [
                        Color(red: 0.46, green: 0.56, blue: 0.98).opacity(0.32),
                        Color(red: 0.54, green: 0.36, blue: 0.78).opacity(0.26),
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            }
        }
    }

    private var expectedTint: some View {
        surfaceShape
            .fill(Color.white.opacity(isHovered ? 0.072 : 0.06))
    }

    private var expectedBehindTint: some View {
        surfaceShape
            .fill(Color.white.opacity(isHovered ? 0.1 : 0.08))
    }

    private var baseFillOpacity: Double {
        isHovered ? 0.056 : 0.04
    }

    var body: some View {
        content
            .padding(contentInsets)
            .background {
                GeometryReader { geometry in
                    ZStack(alignment: .leading) {
                        surfaceShape
                            .fill(Color.white.opacity(baseFillOpacity))

                        if window.available {
                            if showsExpectedOverlay {
                                tintedFill
                                    .frame(width: geometry.size.width)
                                    .mask(alignment: .leading) {
                                        surfaceRangeMask(
                                            totalWidth: geometry.size.width,
                                            startFraction: 0,
                                            endFraction: currentFraction,
                                            roundTrailing: true
                                        )
                                    }

                                expectedBehindTint
                                    .frame(width: geometry.size.width)
                                    .mask(alignment: .leading) {
                                        surfaceRangeMask(
                                            totalWidth: geometry.size.width,
                                            startFraction: 0,
                                            endFraction: expectedFraction,
                                            roundTrailing: true
                                        )
                                    }
                            } else {
                                expectedTint
                                    .frame(width: geometry.size.width)
                                    .mask(alignment: .leading) {
                                        surfaceRangeMask(
                                            totalWidth: geometry.size.width,
                                            startFraction: 0,
                                            endFraction: expectedFraction,
                                            roundTrailing: true
                                        )
                                    }

                                tintedFill
                                    .frame(width: geometry.size.width)
                                    .mask(alignment: .leading) {
                                        surfaceRangeMask(
                                            totalWidth: geometry.size.width,
                                            startFraction: 0,
                                            endFraction: currentFraction,
                                            roundTrailing: true
                                        )
                                    }
                            }
                        }
                    }
                }
            }
            .clipShape(surfaceShape)
            .overlay {
                if isActive {
                    surfaceShape
                        .stroke(Color.white.opacity(0.7), lineWidth: 2)
                }
            }
    }

    private func surfaceRangeMask(
        totalWidth: CGFloat,
        startFraction: CGFloat,
        endFraction: CGFloat,
        roundTrailing: Bool
    ) -> some View {
        let start = min(1, max(0, startFraction))
        let end = min(1, max(start, endFraction))
        let startWidth = totalWidth * start
        let segmentWidth = totalWidth * (end - start)
        let trailingWidth = max(totalWidth - startWidth - segmentWidth, 0)

        return HStack(spacing: 0) {
            Color.clear
                .frame(width: startWidth)

            UnevenRoundedRectangle(
                topLeadingRadius: start == 0 ? topCornerRadius : 0,
                bottomLeadingRadius: start == 0 ? bottomCornerRadius : 0,
                bottomTrailingRadius: roundTrailing ? bottomCornerRadius : 0,
                topTrailingRadius: roundTrailing ? topCornerRadius : 0,
                style: .continuous
            )
            .fill(Color.white)
            .frame(width: max(segmentWidth, 0))

            Color.clear
                .frame(width: trailingWidth)
        }
        .frame(width: totalWidth, alignment: .leading)
    }
}

private struct AccountCardMenuTrigger: NSViewRepresentable {
    let canRemove: Bool
    let onEditDisplayName: () -> Void
    let onRemove: () -> Void
    let onHoverChanged: (Bool) -> Void
    let manualLockDeadline: Date?
    let manualLockReset: Date?
    let onManualLock: (Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            onEditDisplayName: onEditDisplayName,
            onRemove: onRemove,
            onManualLock: onManualLock
        )
    }

    func makeNSView(context: Context) -> MenuTriggerView {
        let view = MenuTriggerView()
        view.coordinator = context.coordinator
        view.onHoverChanged = onHoverChanged
        view.canRemove = canRemove
        view.manualLockDeadline = manualLockDeadline
        view.manualLockReset = manualLockReset
        return view
    }

    func updateNSView(_ nsView: MenuTriggerView, context: Context) {
        context.coordinator.onEditDisplayName = onEditDisplayName
        context.coordinator.onRemove = onRemove
        nsView.coordinator = context.coordinator
        nsView.onHoverChanged = onHoverChanged
        nsView.canRemove = canRemove
        nsView.manualLockDeadline = manualLockDeadline
        nsView.manualLockReset = manualLockReset
        context.coordinator.onManualLock = onManualLock
    }

    final class Coordinator: NSObject {
        var onEditDisplayName: () -> Void
        var onRemove: () -> Void
        var onManualLock: (Bool) -> Void

        init(
            onEditDisplayName: @escaping () -> Void,
            onRemove: @escaping () -> Void,
            onManualLock: @escaping (Bool) -> Void
        ) {
            self.onEditDisplayName = onEditDisplayName
            self.onRemove = onRemove
            self.onManualLock = onManualLock
        }

        @objc func handleEditDisplayName() {
            self.onEditDisplayName()
        }

        @MainActor @objc func handleManualLock(_ sender: NSMenuItem) {
            guard let unlock = sender.representedObject as? Bool else { return }
            self.onManualLock(unlock)
        }

        @objc func handleRemove() {
            self.onRemove()
        }
    }

    final class MenuTriggerView: NSView {
        weak var coordinator: Coordinator?
        var onHoverChanged: ((Bool) -> Void)?
        var canRemove = false
        var manualLockDeadline: Date?
        var manualLockReset: Date?
        private var trackingArea: NSTrackingArea?

        override func updateTrackingAreas() {
            super.updateTrackingAreas()

            if let trackingArea {
                self.removeTrackingArea(trackingArea)
            }

            let nextTrackingArea = NSTrackingArea(
                rect: self.bounds,
                options: [.activeInKeyWindow, .inVisibleRect, .mouseEnteredAndExited],
                owner: self,
                userInfo: nil
            )

            self.addTrackingArea(nextTrackingArea)
            self.trackingArea = nextTrackingArea
        }

        override func mouseEntered(with event: NSEvent) {
            super.mouseEntered(with: event)
            self.onHoverChanged?(true)
        }

        override func mouseExited(with event: NSEvent) {
            super.mouseExited(with: event)
            self.onHoverChanged?(false)
        }

        override func mouseDown(with event: NSEvent) {
            guard let coordinator else {
                return
            }

            let menu = NSMenu()
            menu.autoenablesItems = false
            let now = Date()
            let isManuallyLocked = manualLockDeadline.map { $0 > now } ?? false
            let lockItem = NSMenuItem(
                title: isManuallyLocked ? "Unlock" : "Lock until 5h reset",
                action: #selector(Coordinator.handleManualLock(_:)),
                keyEquivalent: ""
            )
            lockItem.representedObject = isManuallyLocked
            lockItem.target = coordinator
            lockItem.isEnabled = isManuallyLocked || (manualLockReset.map { $0 > now } ?? false)
            menu.addItem(lockItem)
            menu.addItem(.separator())


            let editItem = NSMenuItem(
                title: "Edit Display Name…",
                action: #selector(Coordinator.handleEditDisplayName),
                keyEquivalent: ""
            )
            editItem.target = coordinator
            menu.addItem(editItem)

            let removeItem = NSMenuItem(
                title: "Remove",
                action: #selector(Coordinator.handleRemove),
                keyEquivalent: ""
            )
            removeItem.target = coordinator
            removeItem.isEnabled = self.canRemove
            menu.addItem(removeItem)

            NSMenu.popUpContextMenu(menu, with: event, for: self)
        }
    }
}

struct AccountCardView: View {
    static let fixedHeight: CGFloat = accountCardHeight

    let account: AccountSnapshot
    let displayName: String
    let canRemove: Bool
    let onEditDisplayName: () -> Void
    let onRemove: () -> Void
    @ObservedObject var manualLockStore: ManualUsageLockStore = .shared
    @State private var now = Date()
    @State private var isHovered = false
    private let contentInsets = EdgeInsets(top: 12, leading: 16, bottom: 12, trailing: 16)

    private var primaryWindow: UsageWindow {
        account.primaryUsageWindow
    }

    var body: some View {
        self.cardContent
            .frame(maxWidth: .infinity, minHeight: Self.fixedHeight, maxHeight: Self.fixedHeight, alignment: .topLeading)
        .overlay {
            self.cardMenuTrigger
        }
        .onAppear { self.now = Date() }
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { now in
            self.now = now
        }
    }

    private var manualLockDeadline: Date? {
        manualLockStore.deadline(for: account, now: now)
    }

    private var lockCountdown: String? {
        if let deadline = manualLockDeadline { return deadline.ISO8601Format(Date.ISO8601FormatStyle(includingFractionalSeconds: true)) }
        return shouldShowShortHorizonLock(for: account) ? account.fiveHourWindow?.resetsAt : nil
    }

    private var cardContent: some View {
        UsageSurfaceView(
            window: primaryWindow,
            isLocked: manualLockDeadline != nil || isAccountUsageLocked(account),
            isActive: account.isCurrentSystemAccount == true,
            isHovered: isHovered,
            topCornerRadius: accountCardCornerRadius,
            bottomCornerRadius: accountCardCornerRadius,
            contentInsets: contentInsets
        ) {
            self.compactUsageRows
        }
    }

    private var compactUsageRows: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(displayName)
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)

                    if let resetAt = lockCountdown {
                        HStack(alignment: .firstTextBaseline, spacing: 3) {
                            Image(systemName: "lock.fill")
                            Text(formatCountdown(resetAt, now: now))
                                .lineLimit(1)
                        }
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(Color.white.opacity(0.5))
                        .fixedSize(horizontal: true, vertical: false)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("\(manualLockDeadline != nil ? "Manually locked" : "5-hour limit reached"), resets in \(formatCountdown(resetAt, now: now))")
                    }
                }

                Spacer(minLength: 8)

                self.usageHeadlineLabel
                    .fixedSize(horizontal: true, vertical: false)
                    .layoutPriority(1)
            }

            HStack(alignment: .firstTextBaseline, spacing: 12) {
                if let accountTag = compactAccountTag(for: account), !accountTag.isEmpty {
                    Text(accountTag)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }

                Spacer(minLength: 8)

                Text(usageWindowResetText(for: primaryWindow))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: true, vertical: false)
                    .layoutPriority(1)
            }

            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(resetCreditsCountText(for: account.resetCredits))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)

                Spacer(minLength: 8)

                if let expiryText = resetCreditsExpiryText(for: account.resetCredits) {
                    Text(expiryText)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .fixedSize(horizontal: true, vertical: false)
                        .layoutPriority(1)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.top, 6)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private var usageHeadlineLabel: some View {
        let now = Date()

        return HStack(alignment: .firstTextBaseline, spacing: 0) {
            Text(percentageText(for: primaryWindow, now: now))

            if let deltaText = usageDeltaText(for: primaryWindow, now: now) {
                Text(deltaText)
                    .foregroundStyle(.secondary)
            }
        }
        .font(.headline.weight(.semibold))
    }

    private var cardMenuTrigger: some View {
        AccountCardMenuTrigger(
            canRemove: canRemove,
            onEditDisplayName: onEditDisplayName,
            onRemove: onRemove,
            onHoverChanged: { hovering in
                self.isHovered = hovering
            },
            manualLockDeadline: manualLockDeadline,
            manualLockReset: manualLockStore.availableReset(for: account, now: now),
            onManualLock: { unlock in
                if unlock {
                    manualLockStore.unlock(account)
                } else {
                    manualLockStore.lock(account)
                }
                now = Date()
            }
        )
    }

}
