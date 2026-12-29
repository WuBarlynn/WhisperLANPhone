import SwiftUI
import WhisperLANTransport

struct LANPanel: View {
    @ObservedObject var client: LANClient
    @State private var text = ""
    @State private var name = "我的 iPhone"
    @State private var editingPeer: TrustedPeer?
    @State private var scanning = false
    var body: some View {
        Section("连接 Mac") {
            Text(client.status).textSelection(.enabled)
            if client.mediaActive { Label("正在接收 / 转录 Mac 音频", systemImage: "waveform") }
            TextField("手机显示名称", text: $name).disabled(client.connecting || client.connected)
            TextField("粘贴 Mac 配对文本", text: $text, axis: .vertical)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .disabled(client.connecting || client.connected)
            HStack {
                Button("配对新 Mac") {
                    client.pair(using: text, name: name); text = ""
                }.disabled(text.isEmpty || client.connecting || client.connected)
                if client.connected || client.connecting || client.reconnecting { Button("断开") { client.disconnect() } }
            }.buttonStyle(.borderless)
            Button("扫描 Mac 配对二维码", systemImage: "qrcode.viewfinder") { scanning = true }
                .buttonStyle(.borderless).disabled(client.connecting || client.connected)
            ForEach(client.peers) { peer in
                VStack(alignment: .leading) {
                    Text(peer.name).font(.headline)
                    Text((try? PeerEndpoint(host: peer.host, port: peer.port).display) ?? peer.host).font(.caption)
                    HStack {
                        Button("连接") { client.connect(peer) }.disabled(client.connecting || client.connected)
                        Button("撤销配对", role: .destructive) { client.revoke(peer.id) }
                    }.buttonStyle(.borderless)
                    Button("搜索 Mac / 更改地址") { editingPeer = peer }
                        .buttonStyle(.borderless).disabled(client.connecting || client.connected)
                }
            }
            if client.probeFrames > 0 { Text("测试帧 \(client.probeFrames)/50 · \(client.probeSamples) 样本").monospacedDigit() }
            Text("配对后先在本机加载英语模型，再到 WhisperCaption 点击 Start。正在识别时保持本 App 前台；正常 Stop 后可直接开始下一次，切后台后需手动重连。")
                .font(.caption).foregroundStyle(.secondary)
        }.onAppear { client.refresh() }
            .sheet(item: $editingPeer) { peer in
                PeerAddressSheet(peer: peer, client: client)
            }
            .sheet(isPresented: $scanning) {
                PairingScannerView { payload in
                    guard !client.connecting, !client.connected else { return }
                    client.pair(using: payload, name: name); text = ""
                }
            }
    }
}

private struct PeerAddressSheet: View {
    let peer: TrustedPeer
    @ObservedObject var client: LANClient
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @StateObject private var discovery = LANDiscovery()
    @State private var resolveTask: Task<Void, Never>?
    @State private var host: String
    @State private var port: String
    @State private var error: String?

    init(peer: TrustedPeer, client: LANClient) {
        self.peer = peer; self.client = client
        _host = State(initialValue: peer.host); _port = State(initialValue: String(peer.port))
    }
    var body: some View {
        NavigationStack {
            Form {
                Section("局域网中的 Mac") {
                    Text(discovery.status).font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Button("重新搜索") { discovery.start(); error = nil }.disabled(discovery.resolving || phase != .active)
                        if discovery.searching {
                            Button("停止搜索") { stopDiscovery() }
                        }
                        if discovery.resolving { ProgressView() }
                    }.buttonStyle(.borderless)
                    ForEach(discovery.services) { service in
                        Button("连接 \(service.name)") {
                            error = nil
                            resolveTask = Task {
                                do {
                                    let endpoint = try await discovery.resolve(service)
                                    try Task.checkCancellation()
                                    guard !client.connecting, !client.connected else { return }
                                    client.connect(peer, endpoint: endpoint); dismiss()
                                } catch is CancellationError {
                                    // Closing or backgrounding this sheet must not start a connection.
                                } catch { self.error = error.localizedDescription }
                            }
                        }.disabled(discovery.resolving || client.connecting || client.connected || phase != .active)
                    }
                    Text("在 Mac 设置中核对发现名称。选中后仍会验证原配对身份；首次配对请返回扫码或粘贴配对文本。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("\(peer.name) 的新地址") {
                    TextField("Mac 主机名或 IP 地址", text: $host)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    TextField("端口", text: $port).keyboardType(.numberPad)
                    Text("在 Mac 的 Speech Recognition 设置中查看地址。只填写主机名或 IP，端口单独填写；通常为 49173。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section {
                    Text("验证原 Mac 身份成功后才保存新地址。连接失败会保留旧地址，无需重新配对。")
                    if let error { Text(error).foregroundStyle(.red) }
                    Button("验证并连接") {
                        do {
                            guard let port = UInt16(port.trimmingCharacters(in: .whitespacesAndNewlines)) else { throw TransportError.invalidEndpoint }
                            let endpoint = try PeerEndpoint(host: host, port: port)
                            client.connect(peer, endpoint: endpoint); dismiss()
                        } catch { self.error = error.localizedDescription }
                    }.disabled(discovery.resolving || client.connecting || client.connected || phase != .active)
                }
            }
            .navigationTitle("查找已配对 Mac")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } } }
            .onAppear { if phase == .active { discovery.start() } }
            .onDisappear { stopDiscovery() }
            .onChange(of: phase) { _, phase in if phase != .active { stopDiscovery() } }
        }
    }
    private func stopDiscovery() {
        resolveTask?.cancel(); resolveTask = nil; discovery.stop()
    }
}
