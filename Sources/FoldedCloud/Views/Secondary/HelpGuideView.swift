import FoldedCore
import SwiftUI

/// Unobtrusive native macOS Help & FAQ sheet accessible from the `?` button in Settings or Menu Bar.
struct HelpGuideView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    let onClose: () -> Void

    @State private var expandedFAQ: Set<Int> = [0]

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack(spacing: 10) {
                Image("BrandLogo")
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 24, height: 24)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                Text(L10n.tr("help.title"))
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                Button(L10n.tr("common.done")) { onClose() }
                    .buttonStyle(.borderedProminent)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    // Quick Start 4-Step Card
                    VStack(alignment: .leading, spacing: 8) {
                        Text(L10n.tr("help.quickStart"))
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .padding(.leading, 8)

                        VStack(spacing: 12) {
                            quickStepRow(
                                number: "1",
                                title: L10n.tr("help.qs1.title"),
                                detail: L10n.tr("help.qs1.detail")
                            )
                            Divider().padding(.leading, 32)
                            quickStepRow(
                                number: "2",
                                title: L10n.tr("help.qs2.title"),
                                detail: L10n.tr("help.qs2.detail")
                            )
                            Divider().padding(.leading, 32)
                            quickStepRow(
                                number: "3",
                                title: L10n.tr("help.qs3.title"),
                                detail: L10n.tr("help.qs3.detail")
                            )
                            Divider().padding(.leading, 32)
                            quickStepRow(
                                number: "4",
                                title: L10n.tr("help.qs4.title"),
                                detail: L10n.tr("help.qs4.detail")
                            )
                        }
                        .padding(14)
                        .background(cardBackground)
                    }

                    // FAQ Accordion
                    VStack(alignment: .leading, spacing: 8) {
                        Text(L10n.tr("help.faqHeading"))
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .padding(.leading, 8)

                        VStack(spacing: 0) {
                            faqItem(
                                index: 0,
                                question: L10n.tr("help.faq1.q")
                            ) {
                                VStack(alignment: .leading, spacing: 10) {
                                    Text(L10n.tr("help.faq1.a"))
                                        .font(.system(size: 12.5))
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)

                                    HStack(spacing: 8) {
                                        Button(L10n.tr("onboarding.openSystemSettings")) {
                                            Task { await model.openFileProviderSettings() }
                                        }
                                        .buttonStyle(.borderedProminent)

                                        Button(L10n.tr("help.reconnectDrive")) {
                                            Task { await model.reregisterFileProvider() }
                                        }
                                        .buttonStyle(.bordered)
                                    }
                                }
                            }

                            Divider().padding(.leading, 14)

                            faqItem(
                                index: 1,
                                question: L10n.tr("help.faq2.q")
                            ) {
                                Text(L10n.tr("help.faq2.a"))
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }

                            Divider().padding(.leading, 14)

                            faqItem(
                                index: 2,
                                question: L10n.tr("help.faq3.q")
                            ) {
                                Text(L10n.tr("help.faq3.a"))
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }

                            Divider().padding(.leading, 14)

                            faqItem(
                                index: 3,
                                question: L10n.tr("help.faq4.q")
                            ) {
                                Text(L10n.tr("help.faq4.a"))
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }

                            Divider().padding(.leading, 14)

                            faqItem(
                                index: 4,
                                question: L10n.tr("help.faq5.q")
                            ) {
                                Text(L10n.tr("help.faq5.a"))
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }

                            Divider().padding(.leading, 14)

                            faqItem(
                                index: 5,
                                question: L10n.tr("help.faq6.q")
                            ) {
                                Text(L10n.tr("help.faq6.a"))
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }

                            Divider().padding(.leading, 14)

                            faqItem(
                                index: 6,
                                question: L10n.tr("help.faq7.q")
                            ) {
                                Text(L10n.tr("help.faq7.a"))
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }

                            Divider().padding(.leading, 14)

                            faqItem(
                                index: 7,
                                question: L10n.tr("help.faq8.q")
                            ) {
                                Text(L10n.tr("help.faq8.a"))
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .background(cardBackground)
                    }
                }
                .padding(20)
            }
        }
        .frame(width: 590, height: 580)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func quickStepRow(number: String, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(number)
                .font(.system(size: 11, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
                .frame(width: 22, height: 22)
                .background(Circle().fill(Color.accentColor))
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                Text(detail)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func faqItem<Content: View>(
        index: Int,
        question: String,
        @ViewBuilder answer: @escaping () -> Content
    ) -> some View {
        let isExpanded = expandedFAQ.contains(index)

        return VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                    if isExpanded {
                        expandedFAQ.remove(index)
                    } else {
                        expandedFAQ.insert(index)
                    }
                }
            } label: {
                HStack(alignment: .center, spacing: 10) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .frame(width: 14)

                    Text(question)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)

                    Spacer(minLength: 4)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                answer()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 38)
                    .padding(.trailing, 16)
                    .padding(.bottom, 12)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .clipped()
    }

    private var cardBackground: some View {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(Color(nsColor: .controlBackgroundColor))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.1 : 0.07), lineWidth: 1)
            )
    }
}
