import SwiftUI
import UIKit
import WhisperLANCore
import WhisperLANTransport

struct PhoneBackdrop: View {
    var body: some View {
        LinearGradient(colors: [Color(uiColor: .systemGroupedBackground), Color.cyan.opacity(0.06)],
                       startPoint: .top, endPoint: .bottom).ignoresSafeArea()
    }
}
struct PhoneGlass: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    func body(content: Content) -> some View {
        if reduceTransparency {
            content.background(Color(uiColor: .secondarySystemGroupedBackground), in: Capsule())
        } else if #available(iOS 26.0, *) {
            content.glassEffect(.regular, in: Capsule())
        } else { content.background(.regularMaterial, in: Capsule()) }
    }
}

struct PhoneView: View {
    @ObservedObject var controller: PhoneModelController
    @ObservedObject var client: LANClient
    @ObservedObject var translator: PhoneTranslator
    @Binding var segmentSeconds: Int
    @Binding var livePreview: Bool
    private enum QuickPanel: String, Identifiable { case connection, models; var id: String { rawValue } }
    @State private var quickPanel: QuickPanel?
    @State private var settings: PhoneSettingsPage?
    @State private var pendingSettings: PhoneSettingsPage?
    @State private var showSettings = false
    var body: some View {
        VStack(spacing: 10) {
            if #available(iOS 26.0, *) {
                GlassEffectContainer(spacing: 10) { topBar }
            } else { topBar }
#if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--phone-ui-fixture") {
                Text("界面预览 · 示例对话").font(.caption2).foregroundStyle(.orange)
            }
#endif
            ConversationTimeline(feed: client.captionFeed)
        }
        .padding(.top, 6)
        .background(PhoneBackdrop())
        .sheet(item: $quickPanel, onDismiss: {
            if let next = pendingSettings { pendingSettings = nil; settings = next; showSettings = true }
        }) { panel in
            Group {
                switch panel {
                case .connection: QuickConnectionPanel(client: client) { openSettings(.connection) }
                case .models: QuickModelPanel(controller: controller) { openSettings(.models) }
                }
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showSettings) {
            PhoneSettingsView(controller: controller, client: client, translator: translator,
                segmentSeconds: $segmentSeconds, livePreview: $livePreview,
                path: settings.map { [$0] } ?? [])
        }
    }
    private var topBar: some View {
        HStack(spacing: 8) {
            Button { quickPanel = .connection } label: {
                HStack(spacing: 6) {
                    Circle().fill(client.connected ? Color.green : Color.secondary).frame(width: 6, height: 6)
                    Text(client.connected ? "已连接" : client.reconnecting ? "重连中" : client.connecting ? "连接中" : "未连接")
                        .font(.caption.weight(.medium)).lineLimit(1)
                }.padding(.horizontal, 13).frame(minHeight: 44).modifier(PhoneGlass())
            }.accessibilityLabel("Mac 连接，\(client.connected ? "已连接" : client.reconnecting ? "重连中" : client.connecting ? "连接中" : "未连接")")
            Spacer(minLength: 0)
            Button { quickPanel = .models } label: {
                HStack(spacing: 5) {
                    Image(systemName: controller.selected == nil ? "square.stack.3d.up" : "checkmark.circle")
                    Text(controller.selected?.replacingOccurrences(of: ".en", with: "") ?? (controller.busy ? "准备中" : "未加载"))
                        .lineLimit(1)
                }.font(.caption.weight(.medium)).padding(.horizontal, 12).frame(minHeight: 44).modifier(PhoneGlass())
            }.accessibilityLabel("语音模型，\(controller.selected ?? "未加载")")
            Button { settings = nil; showSettings = true } label: {
                Image(systemName: "slider.horizontal.3").frame(width: 44, height: 44).modifier(PhoneGlass())
            }.accessibilityLabel("设置")
        }.buttonStyle(.plain).padding(.horizontal, 12)
    }
    private func openSettings(_ page: PhoneSettingsPage) {
        pendingSettings = page; quickPanel = nil
    }
}

private struct ConversationTimeline: View {
    @ObservedObject var feed: PhoneCaptionFeed
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var following = TimelineFollowState()
    private var rows: [PhoneCaptionFeed.Row] { feed.timelineRows }
    var body: some View {
        GeometryReader { geometry in
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 14) {
                        if rows.isEmpty {
                            VStack(spacing: 12) {
                                Image(systemName: "bubble.left.and.bubble.right").font(.largeTitle).foregroundStyle(.tertiary)
                                Text("等待对话").font(.headline)
                                Text("连接 Mac 并加载模型后开始识别").font(.subheadline).foregroundStyle(.secondary)
                            }.frame(maxWidth: .infinity).padding(.top, 80)
                        }
                        ForEach(rows) { row in
                            ConversationBubble(row: row,
                                maxWidth: min(680, max(0, geometry.size.width - 48) * (typeSize.isAccessibilitySize ? 0.9 : 0.78)))
                                .frame(maxWidth: .infinity, alignment: row.source == .system ? .leading : .trailing)
                                .id(row.id)
                        }
                        Color.clear.frame(height: 1).id("latest")
                    }.padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 12)
                }
                .onScrollPhaseChange { _, phase, context in
                    if phase == .interacting { following.beginUserScroll() }
                    if phase == .idle {
                        let viewport = context.geometry
                        let distance = viewport.contentSize.height + viewport.contentInsets.bottom - viewport.visibleRect.maxY
                        following.endUserScroll(nearBottom: distance <= 48)
                        if following.followsLatest { proxy.scrollTo("latest", anchor: .bottom) }
                    }
                }
                .onChange(of: feed.generation) { _, _ in following.reset() }
                .onChange(of: rows, initial: true) { _, _ in
                    if following.followsLatest { proxy.scrollTo("latest", anchor: .bottom) }
                }
                .onChange(of: geometry.size) { _, _ in
                    if following.followsLatest { proxy.scrollTo("latest", anchor: .bottom) }
                }
                .overlay(alignment: .bottom) {
                    if !following.followsLatest && !following.userIsScrolling {
                        Button("回到最新", systemImage: "arrow.down") {
                            following.resume(); proxy.scrollTo("latest", anchor: .bottom)
                        }
                        .font(.subheadline.weight(.medium)).padding(.horizontal, 16).padding(.vertical, 12)
                        .modifier(PhoneGlass()).padding(.bottom, 8)
                    }
                }
            }
        }
    }
}

private struct ConversationBubble: View {
    let row: PhoneCaptionFeed.Row
    let maxWidth: CGFloat
    private var microphone: Bool { row.source == .microphone }
    private var shape: UnevenRoundedRectangle {
        UnevenRoundedRectangle(topLeadingRadius: 20, bottomLeadingRadius: microphone ? 20 : 6,
                               bottomTrailingRadius: microphone ? 6 : 20, topTrailingRadius: 20)
    }
    private var timeLabel: String {
        guard let sample = row.startSample else { return "译文补充" }
        let seconds = sample / 16000
        return String(format: "%02llu:%02llu", seconds / 60, seconds % 60)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                Image(systemName: microphone ? "mic.fill" : "speaker.wave.2.fill")
                Text(microphone ? "麦克风" : "系统声音")
                Spacer(minLength: 8)
                Text(timeLabel).monospacedDigit()
            }.font(.caption.weight(.medium)).foregroundStyle(microphone ? Color.accentColor : .secondary)
            Text(row.original.isEmpty ? "暂未识别到文字" : row.original)
                .font(.body).lineSpacing(3)
                .foregroundStyle(row.original.isEmpty ? .secondary : .primary)
                .multilineTextAlignment(.leading)
                .lineLimit(nil)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            if !row.translations.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Divider().padding(.bottom, 2)
                    Text(row.translations.first?.target == "en" ? "English translation" : "译文")
                        .font(.caption2.weight(.medium)).foregroundStyle(.secondary)
                    ForEach(Array(row.translations.enumerated()), id: \.offset) { _, translation in
                        if translation.original != row.original {
                            Text(translation.original).font(.caption).foregroundStyle(.secondary)
                                .multilineTextAlignment(.leading).lineLimit(nil)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Text(translation.translated).font(.body.weight(.medium)).lineSpacing(3)
                            .multilineTextAlignment(.leading).lineLimit(nil)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            if !row.isFinal { Text("正在识别…").font(.caption2).foregroundStyle(.secondary) }
        }
        .textSelection(.enabled)
        .padding(16)
        .frame(maxWidth: maxWidth, alignment: .leading)
        .background {
            shape.fill(Color(uiColor: .secondarySystemGroupedBackground))
            if microphone { shape.fill(Color.accentColor.opacity(0.06)) }
        }
        .overlay { shape.strokeBorder(microphone ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.05), lineWidth: 0.5) }
        .contextMenu {
            Button("复制原文", systemImage: "doc.on.doc") { UIPasteboard.general.string = row.original }
            if !row.translations.isEmpty {
                Button("复制译文", systemImage: "character.bubble") {
                    UIPasteboard.general.string = row.translations.map(\.translated).joined(separator: "\n")
                }
                Button("复制双语文本", systemImage: "text.bubble") {
                    UIPasteboard.general.string = ([row.original] + row.translations.map(\.translated)).joined(separator: "\n\n")
                }
            }
        }
        .accessibilityElement(children: .contain)
    }
}
