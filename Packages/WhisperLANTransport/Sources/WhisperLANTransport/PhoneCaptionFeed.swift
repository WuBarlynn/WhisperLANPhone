import Foundation
import Combine
import CryptoKit
import WhisperLANCore

/// Display-only, bounded in-memory state. Never retains PCM or schedules inference.
@MainActor public final class PhoneCaptionFeed: ObservableObject {
    public struct Caption: Identifiable, Equatable {
        public var id: UUID { value.segmentID }
        public let source: AudioSource
        public let value: MediaCaption
        public let order: UInt64
        /// Shared Mac sample position: stream origin (µs × 16) + voiced sample.
        public let timelinePosition: UInt64
    }
    /// One raw segment can contain several sentences, and one sentence can
    /// span several segments. Keep only the pieces covered by the original.
    struct PieceID: Hashable {
        let segment: UUID
        let index: Int
    }
    enum Association: Equatable {
        case bound(AudioSource, [PieceID])
        case ambiguous
        case standalone
    }
    public struct Translation: Identifiable, Equatable {
        public let id: UUID
        public let value: PhoneTranslation
        public let audioSource: AudioSource?
        public let captionID: UUID?
        let pieceIndex: Int
        let association: Association
        public var associatedCaptionIDs: Set<UUID> {
            guard case .bound(_, let pieces) = association else { return [] }
            return Set(pieces.map(\.segment))
        }
        public let timelinePosition: UInt64
        public let updatedOrder: UInt64
        public let order: UInt64
    }
    public private(set) var captions: [Caption] = []
    public private(set) var translations: [Translation] = []
    @Published public private(set) var generation = UUID()
    @Published public private(set) var timelineRows: [Row] = []
    private var cachedGroups: [Group] = []
    private var sequence: UInt64 = 0
    /// v5 absolute positions include the stream anchor; the timeline shows time
    /// since the first v5 caption instead of a huge boot-relative value.
    private var baseline: UInt64?
    public init() {}
    public func latest(_ source: AudioSource) -> Caption? { captions.last { $0.source == source } }
    public func reset() {
        generation = UUID(); sequence = 0; captions.removeAll(); translations.removeAll(); cachedGroups.removeAll()
        baseline = nil; timelineRows = []
    }
    func record(_ caption: MediaCaption, source: AudioSource, originMicros: UInt64? = nil) {
        // Empty results retract earlier tokens too; retain their revision/final
        // marker so a late draft cannot resurrect text that the decoder removed.
        guard caption.text.utf8.count <= 16384 else { return }
        let voiced = caption.voiceStartSample ?? caption.start.value
        let position = originMicros.map { origin in
            let base = origin > UInt64.max / 16 ? UInt64.max : origin * 16
            return base > UInt64.max - voiced ? UInt64.max : base + voiced
        } ?? voiced
        if originMicros != nil, baseline == nil { baseline = position }
        if let index = captions.firstIndex(where: { $0.id == caption.segmentID }) {
            guard !captions[index].value.isFinal, caption.revision > captions[index].value.revision else { return }
            captions[index] = Caption(source: source, value: caption, order: captions[index].order,
                                      timelinePosition: captions[index].timelinePosition)
            rebuildTimeline(refreshGroups: true)
            return
        }
        sequence += 1
        captions.append(Caption(source: source, value: caption, order: sequence, timelinePosition: position))
        if captions.count > 40 { captions.removeFirst(captions.count - 40) }
        rebuildTimeline(refreshGroups: true)
    }
    func record(_ translation: PhoneTranslation, generation: UUID, audioSource: AudioSource? = nil, captionID: UUID? = nil) {
        record([translation], generation: generation, audioSource: audioSource, captionID: captionID)
    }
    /// Snapshot the entire request before the first await. Identical sentences
    /// must have different slots even when their translated text is cached.
    func translationAssociations(for pieces: [CaptionPunctuation.Piece], audioSource: AudioSource?, captionID: UUID?) -> [Association] {
        associations(for: pieces.map(\.text), audioSource: audioSource, captionID: captionID)
    }

    private func associations(for texts: [String], audioSource: AudioSource?, captionID: UUID?) -> [Association] {
        let groups = cachedGroups.filter { audioSource == nil || $0.source == audioSource }
        // Remote drafts keep their ASR ID. Mac split/merged bubbles have their
        // own ID, so only use a direct constraint when the raw ID is present.
        let direct = captions.first { $0.id == captionID }?.id
        func match(_ group: Group, _ text: String) -> Association? {
            guard let pieces = group.coverage(of: text),
                  direct == nil || pieces.contains(where: { $0.segment == direct }) else { return nil }
            return .bound(group.source, pieces)
        }

        // Neighbouring sentences can disambiguate e.g. "Yes. Yes. Let's go."
        // A Mac bubble may begin or end partway through a phone sentence.
        var aligned: [Association]?
        if texts.count > 1, groups.count >= texts.count {
            for start in 0...(groups.count - texts.count) {
                var run: [Association] = []
                for (offset, text) in texts.enumerated() {
                    let group = groups[start + offset]
                    guard group.source == groups[start].source,
                          offset == 0 || group.text.hasPrefix(text),
                          offset == texts.count - 1 || group.text.hasSuffix(text),
                          let owner = match(group, text) else { break }
                    run.append(owner)
                }
                guard run.count == texts.count else { continue }
                if aligned != nil { aligned = nil; break }
                aligned = run
            }
        }

        return texts.enumerated().map { index, text in
            if let captionID, let prior = translations.first(where: {
                $0.captionID == captionID && $0.audioSource == audioSource && $0.pieceIndex == index && $0.value.original == text
            }), case .bound = prior.association {
                return prior.association
            }
            if let aligned { return aligned[index] }
            // Without a unique sequence, do not map two equal request slots
            // onto the same remaining sentence.
            guard texts.firstIndex(of: text) == texts.lastIndex(of: text) else { return .ambiguous }
            var owner: Association?
            for group in groups where group.text.contains(text) {
                if let direct, !group.pieces.contains(where: { $0.id.segment == direct }) { continue }
                guard owner == nil, let candidate = match(group, text) else { return .ambiguous }
                owner = candidate
            }
            // Missing direct text was retracted. An ambiguous match must not
            // become unique just because another occurrence later scrolls out.
            return owner ?? (direct == nil ? .standalone : .ambiguous)
        }
    }

    /// v5 explicit spans: bind each verified request slot to the segment revision
    /// and byte range it was built from. Any missing caption, revision mismatch or
    /// range that cannot be decoded exactly rejects the whole batch.
    func associations(for values: [PhoneTranslation], spans: [TranslationSpan], audioSource: AudioSource) -> [Association]? {
        guard values.count == spans.count else { return nil }
        let groups = cachedGroups.filter { $0.source == audioSource }
        var result: [Association] = []
        for (value, span) in zip(values, spans) {
            guard let caption = captions.first(where: { $0.id == span.segmentID }),
                  caption.value.revision == span.segmentRevision,
                  let group = groups.first(where: { candidate in
                      candidate.pieces.contains { $0.id.segment == span.segmentID && $0.segmentBytes.overlaps(span.pieceStart..<span.pieceEnd) }
                  }) else { return nil }
            let ids = group.pieces.filter {
                $0.id.segment == span.segmentID && $0.segmentBytes.overlaps(span.pieceStart..<span.pieceEnd)
            }.map(\.id)
            guard !ids.isEmpty else { return nil }
            let segmentBytes = Array(caption.value.text.utf8)
            guard span.bubbleEnd <= segmentBytes.count,
                  span.pieceEnd <= segmentBytes.count,
                  let text = String(bytes: segmentBytes[span.pieceStart..<span.pieceEnd], encoding: .utf8),
                  text == value.original else { return nil }
            result.append(.bound(audioSource, ids))
        }
        return result
    }
    /// Replaces the phone timeline only after the Mac confirms this exact batch.
    @discardableResult
    func record(_ values: [PhoneTranslation], generation: UUID, audioSource: AudioSource, captionID: UUID,
                spans: [TranslationSpan]) -> Bool {
        guard !values.isEmpty, values.count <= 32, generation == self.generation,
              let owners = associations(for: values, spans: spans, audioSource: audioSource) else { return false }
        record(values, generation: generation, audioSource: audioSource, captionID: captionID, associations: owners)
        return generation == self.generation
    }
    /// Replace every sentence of this Mac bubble as one revision, not an append.
    func record(_ values: [PhoneTranslation], generation: UUID, audioSource: AudioSource?, captionID: UUID?, associations snapshot: [Association]? = nil) {
        guard generation == self.generation, !values.isEmpty, values.count <= 32,
              values.allSatisfy({ !$0.translated.isEmpty && $0.translated.utf8.count <= 4096 &&
                  (try? PhoneTranslation.validate(text: $0.original, source: $0.source, target: $0.target)) != nil }) else { return }
        let owners = snapshot ?? associations(for: values.map(\.original), audioSource: audioSource, captionID: captionID)
        guard owners.count >= values.count else { return }
        let old = translations
        if let captionID { translations.removeAll { $0.captionID == captionID && $0.audioSource == audioSource } }
        for (index, value) in values.enumerated() {
            let previous = old.first {
                $0.captionID == captionID && $0.audioSource == audioSource && $0.pieceIndex == index &&
                $0.value.original == value.original && $0.value.source == value.source && $0.value.target == value.target
            }
            if captionID == nil, let previous { translations.removeAll { $0.id == previous.id } }
            sequence += 1
            translations.append(Translation(id: previous?.id ?? UUID(), value: value, audioSource: audioSource, captionID: captionID,
                pieceIndex: index, association: owners[index],
                timelinePosition: previous?.timelinePosition ?? captions.map(\.timelinePosition).max() ?? 0,
                updatedOrder: sequence, order: previous?.order ?? sequence))
        }
        if translations.count > 24 { translations.removeFirst(translations.count - 24) }
        rebuildTimeline()
    }
    public struct Row: Identifiable, Equatable {
        public let id: UUID
        public let source: AudioSource
        public let startSample: UInt64?
        public let timelinePosition: UInt64
        public let original: String
        public let isFinal: Bool
        public var translations: [PhoneTranslation]
        public let order: UInt64
    }
    public func conversation(for source: AudioSource) -> [Row] {
        timelineRows.filter { $0.source == source }.sorted { $0.order < $1.order }
    }

    private struct Group {
        let id: UUID
        let source: AudioSource
        let start: UInt64
        let order: UInt64
        var text: String
        var terminated: Bool
        var final: Bool
        var pieces: [(id: PieceID, bytes: Range<Int>, segmentBytes: Range<Int>)]

        func coverage(of original: String) -> [PieceID]? {
            guard let range = text.range(of: original),
                  text.range(of: original, options: .backwards) == range else { return nil }
            let start = text.utf8.distance(from: text.startIndex, to: range.lowerBound)
            let end = text.utf8.distance(from: text.startIndex, to: range.upperBound)
            let ids = pieces.compactMap { $0.bytes.overlaps(start..<end) ? $0.id : nil }
            return ids.isEmpty ? nil : ids
        }
    }
    private func groups(for source: AudioSource) -> [Group] {
        let originals = captions.filter { $0.source == source }.sorted {
            $0.timelinePosition == $1.timelinePosition ? $0.order < $1.order : $0.timelinePosition < $1.timelinePosition
        }
        var result: [Group] = []
        for caption in originals {
            var cursor = caption.value.text.startIndex
            for (index, piece) in CaptionPunctuation.split(caption.value.text).enumerated() {
                let pieceID = PieceID(segment: caption.id, index: index)
                let match = caption.value.text.range(of: piece.text, range: cursor..<caption.value.text.endIndex)
                if let match { cursor = match.upperBound }
                let segmentStart = match.map { caption.value.text.utf8.distance(from: caption.value.text.startIndex, to: $0.lowerBound) } ?? 0
                let segmentBytes = segmentStart..<(segmentStart + piece.text.utf8.count)
                if let last = result.indices.last, !result[last].terminated {
                    result[last].text = CaptionPunctuation.join(result[last].text, piece.text)
                    result[last].terminated = piece.terminated
                    result[last].final = result[last].final && caption.value.isFinal
                    let end = result[last].text.utf8.count
                    result[last].pieces.append((pieceID, (end - piece.text.utf8.count)..<end, segmentBytes))
                } else {
                    let digest = Array(SHA256.hash(data: Data("\(caption.id.uuidString):\(index)".utf8)))
                    let id = index == 0 ? caption.id : UUID(uuid: (digest[0], digest[1], digest[2], digest[3], digest[4], digest[5], digest[6], digest[7], digest[8], digest[9], digest[10], digest[11], digest[12], digest[13], digest[14], digest[15]))
                    let relative = baseline.map { caption.timelinePosition >= $0 ? caption.timelinePosition - $0 : 0 } ?? caption.timelinePosition
                    result.append(Group(id: id, source: source, start: relative, order: caption.order * 128 + UInt64(index),
                        text: piece.text, terminated: piece.terminated, final: caption.value.isFinal,
                        pieces: [(pieceID, 0..<piece.text.utf8.count, segmentBytes)]))
                }
            }
        }
        return result
    }
    private func makeConversation(for source: AudioSource, allGroups: [Group]) -> [Row] {
        let scoped = allGroups.filter { $0.source == source }
        var assigned: [UUID: [Translation]] = [:]
        var standalone: [Row] = []
        for entry in translations {
            switch entry.association {
            case .bound(let ownerSource, let pieces):
                // Revalidate only the original pieces, even when a group grew
                // or lost its prefix. Never fall back to another occurrence.
                guard source == ownerSource, let first = pieces.first,
                      let owner = scoped.first(where: { $0.pieces.contains { $0.id == first } }),
                      owner.coverage(of: entry.value.original) == pieces else { continue }
                assigned[owner.id, default: []].append(entry)
            case .ambiguous:
                continue
            case .standalone:
                guard entry.audioSource == source else { continue }
                standalone.append(Row(id: entry.id, source: source, startSample: nil, timelinePosition: entry.timelinePosition,
                    original: entry.value.original, isFinal: true, translations: [entry.value], order: entry.order * 128))
            }
        }
        return scoped.map { group in
            Row(id: group.id, source: source, startSample: group.start, timelinePosition: group.start, original: group.text,
                isFinal: group.final, translations: mergedTranslations(assigned[group.id] ?? [], original: group.text), order: group.order)
        } + standalone
    }
    /// Longest coverage wins over shorter drafts, even if a short result arrives
    /// late. Disjoint translated fragments are joined in source order, once.
    private func mergedTranslations(_ entries: [Translation], original: String) -> [PhoneTranslation] {
        guard let latest = entries.max(by: { $0.updatedOrder < $1.updatedOrder }) else { return [] }
        let ranked = entries.filter { $0.value.target == latest.value.target && $0.value.source == latest.value.source }.sorted {
            if $0.value.original.count != $1.value.original.count { return $0.value.original.count > $1.value.original.count }
            return $0.updatedOrder > $1.updatedOrder
        }
        var selected: [(Range<String.Index>, PhoneTranslation)] = []
        for entry in ranked {
            guard let range = original.range(of: entry.value.original),
                  !selected.contains(where: { $0.0.overlaps(range) }) else { continue }
            selected.append((range, entry.value))
        }
        selected.sort { $0.0.lowerBound < $1.0.lowerBound }
        guard !selected.isEmpty else { return [] }
        return [PhoneTranslation(original: selected.map { $0.1.original }.reduce("", CaptionPunctuation.join),
            translated: selected.map { $0.1.translated }.reduce("", CaptionPunctuation.join), source: latest.value.source, target: latest.value.target)]
    }

    /// Audio start positions, not decoder completion times, order both speakers.
    /// Unmatched translation-only rows retain their first observed timeline position.
    public func timeline() -> [Row] {
        timelineRows
    }

    /// Match and sort once per accepted update, not on each SwiftUI layout pass.
    private func rebuildTimeline(refreshGroups: Bool = false) {
        if refreshGroups { cachedGroups = AudioSource.allCases.flatMap { groups(for: $0) } }
        let updated = AudioSource.allCases.flatMap { makeConversation(for: $0, allGroups: cachedGroups) }.sorted {
            if $0.timelinePosition != $1.timelinePosition { return $0.timelinePosition < $1.timelinePosition }
            return $0.order < $1.order
        }
        let bounded = Array(updated.suffix(80))
        if bounded != timelineRows { timelineRows = bounded }
    }

#if DEBUG
    /// Opt-in simulator layout fixture; compiled out of the distributed Release app.
    public func loadInterfaceFixture() {
        reset()
        for index in 1...3 {
            let text = "System message \(index). Here is an earlier part of our conversation."
            record(.init(streamID: 1, segmentID: UUID(), start: UInt64(index * 64000), end: UInt64(index * 64000 + 16000), text: text), source: .system)
            record(.init(original: text, translated: "系统声音第 \(index) 句：这是先前的对话内容。", source: "en", target: "zh-Hans"), generation: generation, audioSource: .system)
            let reply = "Microphone reply \(index). I understand, please continue."
            record(.init(streamID: 2, segmentID: UUID(), start: UInt64(index * 64000 + 32000), end: UInt64(index * 64000 + 48000), text: reply), source: .microphone)
            record(.init(original: reply, translated: "麦克风第 \(index) 句：明白了，请继续。", source: "en", target: "zh-Hans"), generation: generation, audioSource: .microphone)
        }
        let original = "We can review the design together. The iPhone displays live captions while translation runs locally, then sends both texts back to the Mac."
        record(.init(streamID: 1, segmentID: UUID(), start: 256000, end: 288000, text: original), source: .system)
        record(.init(original: original, translated: "我们可以一起检查这个设计。iPhone 会实时显示字幕，在本地完成翻译后，将原文和译文一起传回 Mac。", source: "en", target: "zh-Hans"), generation: generation, audioSource: .system)
        record(.init(streamID: 2, segmentID: UUID(), start: 288000, end: 304000, text: "Let’s check the latest caption as I speak", isFinal: false), source: .microphone)
    }
#endif
}
