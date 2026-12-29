import SwiftUI
import WhisperLANTransport

struct MediaStatisticsView: View {
    let statistics: MediaStatistics
    let active: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("\(active ? "当前" : "上次")会话 · 最长 \(statistics.segmentation.rawValue) 秒 · 已完成 \(statistics.completedSegments) 段")
            Text("解码中文字更新：\(statistics.tokenUpdates) 次 · 复用定稿：\(statistics.reusedFinals) 次")
            Text("临时更新：\(statistics.interimUpdates) 次 · \(statistics.livePreview ? "实时更新开启" : "仅定稿")")
            if statistics.livePreview {
                Text("当前临时更新门槛：新增 \(statistics.previewIntervalSeconds) 秒音频 · 已跳过 \(statistics.supersededPreviews) 次过时草稿")
                if statistics.thermalConstrained {
                    Text("设备发热，已将临时更新门槛提高至 4 秒；定稿仍优先，积压超限时停止。冷却后恢复按推理耗时调整。")
                        .foregroundStyle(.secondary)
                } else if statistics.previewIntervalSeconds > 1 {
                    Text("模型处理较慢，已减少临时重算；定稿优先。处理恢复后会逐步提高更新频率。")
                        .foregroundStyle(.secondary)
                }
            }
            Text(String(format: "未定稿音频：系统 %.1f 秒 · 麦克风 %.1f 秒",
                Double(statistics.systemWaitingSamples) / 16000, Double(statistics.microphoneWaitingSamples) / 16000))
            Text(String(format: "已定稿待计算：系统 %.1f 秒 · 麦克风 %.1f 秒",
                Double(statistics.systemQueuedFinalSamples) / 16000, Double(statistics.microphoneQueuedFinalSamples) / 16000))
            Text("未定稿音频包含正在收集的语句，并不全部是计算排队。")
                .foregroundStyle(.secondary)
            if let source = statistics.decodingSource {
                Text("正在转录：\(source == .system ? "系统声音" : "麦克风")")
            }
            if statistics.lastReusedFinal { Text("最近定稿复用相同音频的已完成识别，未再次调用模型。") }
            if !statistics.lastReusedFinal, let audio = statistics.lastAudioSeconds, let decode = statistics.lastDecodeSeconds, let ratio = statistics.lastRTF {
                Text(statistics.lastWasFinal ? "最近一次：定稿" : "最近一次：临时识别")
                Text(String(format: "耗时：%.2f 秒转录 / %.1f 秒音频 · 比值 %.2f", decode, audio, ratio))
                Text("来源：\(statistics.lastSource == .system ? "系统声音" : "麦克风")。两路共享一个模型；单段耗时不等于端到端字幕延迟。")
                    .foregroundStyle(.secondary)
            }
        }.font(.caption).monospacedDigit()
    }
}
