import SwiftUI
import WhisperLANCore
import WhisperLANTransport

struct QuickConnectionPanel: View {
    @ObservedObject var client: LANClient
    let manage: () -> Void
    @AppStorage("phone.automaticReconnect.v1") private var automaticReconnect = true
    var body: some View {
        NavigationStack {
            List {
                Section {
                    Label(client.status, systemImage: client.connected ? "checkmark.circle" : "laptopcomputer")
                        .font(.subheadline)
                    if client.connected || client.connecting || client.reconnecting {
                        Button(client.connecting || client.reconnecting ? "取消连接" : "断开连接", role: .destructive) { client.disconnect() }
                    }
                }
                Section {
                    Toggle("断线后自动重连", isOn: $automaticReconnect)
                } footer: {
                    Text("仅在前台重试已认证的连接，最多 5 次。重连后需在 Mac 点击 Start 开始新的录音会话。")
                }
                Section("已配对的 Mac") {
                    if client.peers.isEmpty {
                        Text("还没有配对的 Mac").foregroundStyle(.secondary)
                        Button("配对新 Mac", systemImage: "qrcode.viewfinder", action: manage)
                    }
                    ForEach(client.peers) { peer in
                        HStack {
                            VStack(alignment: .leading, spacing: 5) {
                                Text(peer.name).font(.headline)
                                Text(peer.host).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("连接") { client.connect(peer) }
                                .buttonStyle(.borderedProminent).controlSize(.large)
                                .disabled(client.connected || client.connecting)
                        }.padding(.vertical, 4)
                    }
                }
                if !client.peers.isEmpty { Button("配对 / 查找其他 Mac", action: manage) }
            }
            .scrollContentBackground(.hidden).background(PhoneBackdrop())
            .navigationTitle("连接 Mac").navigationBarTitleDisplayMode(.inline)
            .onAppear { client.refresh(); client.automaticReconnectEnabled = automaticReconnect }
            .onChange(of: automaticReconnect) { _, value in client.automaticReconnectEnabled = value }
        }
    }
}

struct QuickModelPanel: View {
    @ObservedObject var controller: PhoneModelController
    let manage: () -> Void
    private var downloaded: [WhisperLANCore.ModelEntry] { controller.models.filter { controller.installed.contains($0.id) } }
    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(controller.status).font(.subheadline)
                    if controller.busy {
                        if controller.remoteActive {
                            Text("请先在 Mac 停止识别，再切换模型。").font(.caption).foregroundStyle(.secondary)
                        } else { ProgressView("正在准备模型…") }
                    }
                }
                Section("已下载的模型") {
                    if downloaded.isEmpty {
                        Text("尚未下载模型").foregroundStyle(.secondary)
                        Button("前往模型设置下载", systemImage: "arrow.down.circle", action: manage)
                            .buttonStyle(.borderedProminent).controlSize(.large)
                    }
                    ForEach(downloaded) { model in
                        HStack {
                            VStack(alignment: .leading, spacing: 5) {
                                Text(model.id).font(.headline)
                                Text(controller.selected == model.id ? "已加载，可开始识别" : "已下载")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(controller.selected == model.id ? "已加载" : "加载") { controller.load(model) }
                                .buttonStyle(.borderedProminent).controlSize(.large)
                                .disabled(controller.busy || !controller.foreground || controller.selected == model.id)
                        }.padding(.vertical, 6)
                    }
                }
                Section {
                    Picker("启动时自动加载", selection: Binding(
                        get: { controller.automaticModelID ?? "" },
                        set: { controller.setAutomaticModel($0.isEmpty ? nil : $0) }
                    )) {
                        Text("关闭").tag("")
                        ForEach(downloaded) { model in Text(model.id).tag(model.id) }
                        if let id = controller.automaticModelID, !controller.installed.contains(id) {
                            Text("\(id)（未安装）").tag(id)
                        }
                    }
                    if !controller.automaticLoadStatus.isEmpty {
                        Text(controller.automaticLoadStatus).font(.caption).foregroundStyle(.secondary)
                    }
                } footer: {
                    Text("打开或回到 App 前台时加载所选模型。仅使用已下载模型，不会自动下载或开始录音。")
                }
                if !downloaded.isEmpty { Button("下载与管理模型", action: manage) }
            }
            .scrollContentBackground(.hidden).background(PhoneBackdrop())
            .navigationTitle("加载模型").navigationBarTitleDisplayMode(.inline)
        }
    }
}
