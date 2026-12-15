import Combine
import Foundation
#if os(iOS)
import UIKit
#endif

struct WalkEvent: Codable, Equatable {
    let cue: Cue
    let offset: TimeInterval
}

struct WalkRecord: Identifiable, Codable, Equatable {
    let id: UUID
    let startedAt: Date
    let isSimulation: Bool
    let completed: Bool
    let activeDuration: TimeInterval // Virtual seconds for simulations.
    let progressMeters: Double // Farthest estimated position along the path, not distance walked.
    let events: [WalkEvent]
    let longestQuiet: TimeInterval // Excludes nominal cue lengths, includes both edges.
    let truncated: Bool

    static let eventLimit = 200

    fileprivate var isValid: Bool {
        guard startedAt.timeIntervalSinceReferenceDate.isFinite,
              (0...31_536_000).contains(activeDuration),
              (0...50_000).contains(progressMeters),
              (0...activeDuration).contains(longestQuiet),
              events.count <= Self.eventLimit, !truncated || events.count == Self.eventLimit else { return false }
        var previous = 0.0
        var gap = 0.0
        for event in events {
            guard (previous...activeDuration).contains(event.offset) else { return false }
            gap = max(gap, event.offset - previous)
            previous = event.offset
        }
        // A later sound redesign must not invalidate older measurements.
        return longestQuiet <= max(gap, activeDuration - previous)
    }
}

// All times within one recording use the same monotonic clock.
final class WalkRecorder {
    private let simulated: Bool
    private let startedAt: Date
    private var lastTick: TimeInterval
    private var paused = false
    private var finished = false
    private var active = 0.0
    private var farthest = 0.0
    private var lastCueEnd = 0.0
    private var longestQuiet = 0.0
    private var events: [WalkEvent] = []
    private var truncated = false

    init(simulated: Bool, startedAt: Date, now: TimeInterval) {
        self.simulated = simulated
        self.startedAt = startedAt
        lastTick = now
    }

    private func advance(to now: TimeInterval) {
        guard now.isFinite, now >= lastTick else { return }
        if !paused { active += now - lastTick }
        lastTick = now
    }

    func pause(at now: TimeInterval) {
        guard !finished, !paused else { return }
        advance(to: now)
        paused = true
    }

    func resume(at now: TimeInterval) {
        guard !finished, paused else { return }
        advance(to: now)
        paused = false
    }

    func observe(progressMeters: Double, cue: Cue?, at now: TimeInterval) {
        guard !finished, !paused else { return }
        advance(to: now)
        if progressMeters.isFinite { farthest = max(farthest, progressMeters) }
        guard let cue else { return }
        // Keep measuring gaps even after the stored timeline fills up.
        longestQuiet = max(longestQuiet, active - lastCueEnd)
        lastCueEnd = max(lastCueEnd, active + cue.duration)
        if events.count < WalkRecord.eventLimit {
            events.append(WalkEvent(cue: cue, offset: active))
        } else {
            truncated = true
        }
    }

    func finish(completed: Bool, at now: TimeInterval) -> WalkRecord? {
        guard !finished else { return nil }
        finished = true
        advance(to: now)
        guard completed || farthest >= 10 || !events.isEmpty || active >= 30 else { return nil }
        return WalkRecord(id: UUID(), startedAt: startedAt, isSimulation: simulated, completed: completed,
                          activeDuration: active, progressMeters: farthest, events: events,
                          longestQuiet: max(longestQuiet, active - lastCueEnd), truncated: truncated)
    }
}

@MainActor
final class WalkHistory: ObservableObject {
    @Published private(set) var records: [WalkRecord] = []
    @Published private(set) var error: String?

    private struct Archive: Codable {
        static let currentVersion = 1
        let version: Int
        let records: [WalkRecord]
    }

    private enum ArchiveError: Error { case unsupportedVersion, invalidRecords, tooLarge }

    private let directory: URL
    private let canAccessArchive: () -> Bool
    private var pending: [WalkRecord] = []
    private var file: URL { directory.appendingPathComponent("walks.json") }
    private static let byteLimit = 1_048_576
    private static let walkLimit = 50
    private static let simulationLimit = 20

    convenience init() {
        self.init(directory: URL.applicationSupportDirectory.appendingPathComponent("WalkHistory")) {
            #if os(iOS)
            UIApplication.shared.isProtectedDataAvailable
            #else
            true
            #endif
        }
    }

    init(directory: URL, canAccessArchive: @escaping () -> Bool = { true }) {
        self.directory = directory
        self.canAccessArchive = canAccessArchive
        update()
    }

    func flushPending() {
        guard canAccessArchive(), !pending.isEmpty else { return }
        let saved = update { [pending] walks in
            for record in pending { Self.insert(record, into: &walks) }
        }
        if saved { pending.removeAll() }
    }

    func add(_ record: WalkRecord) {
        // An arrival can occur while complete file protection is active.
        guard canAccessArchive() else {
            pending.append(record)
            return
        }
        let saved = update { Self.insert(record, into: &$0) }
        if saved { pending.removeAll { $0.id == record.id } }
    }

    private static func insert(_ record: WalkRecord, into walks: inout [WalkRecord]) {
        guard !walks.contains(where: { $0.id == record.id }) else { return }
        walks.insert(record, at: 0)
        walks.sort { $0.startedAt > $1.startedAt }
        var remaining = record.isSimulation ? Self.simulationLimit : Self.walkLimit
        walks.removeAll { walk in
            guard walk.isSimulation == record.isSimulation else { return false }
            remaining -= 1
            return remaining < 0
        }
    }

    func delete(_ id: UUID) {
        remove { $0.id == id }
    }

    func clear(simulated: Bool) {
        remove { $0.isSimulation == simulated }
    }

    private func remove(where matches: @escaping (WalkRecord) -> Bool) {
        let saved = update { $0.removeAll(where: matches) }
        if saved { pending.removeAll(where: matches) }
    }

    // Re-read before every change. A locked, damaged or newer archive must
    // never be mistaken for an empty history, even on the first save.
    @discardableResult
    private func update(_ change: ((inout [WalkRecord]) -> Void)? = nil) -> Bool {
        do {
            var walks = try load()
            if let change {
                change(&walks)
                try save(walks)
            }
            records = walks
            error = nil
            return true
        } catch ArchiveError.unsupportedVersion {
            error = "This walk history needs a different app version. No changes were saved."
        } catch {
            self.error = "Walk history is unavailable. No changes were saved."
        }
        return false
    }

    private func load() throws -> [WalkRecord] {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: file)
        } catch CocoaError.fileNoSuchFile, CocoaError.fileReadNoSuchFile {
            return []
        }
        defer { try? handle.close() }
        let data = try handle.read(upToCount: Self.byteLimit + 1) ?? Data()
        guard data.count <= Self.byteLimit else { throw ArchiveError.tooLarge }
        let decoder = JSONDecoder()
        let walks: [WalkRecord]
        // A bare list can be upgraded losslessly on the next successful edit.
        if let list = try? decoder.decode([WalkRecord].self, from: data) {
            walks = list
        } else {
            struct Header: Decodable { let version: Int }
            let header = try decoder.decode(Header.self, from: data)
            guard header.version == Archive.currentVersion else { throw ArchiveError.unsupportedVersion }
            walks = try decoder.decode(Archive.self, from: data).records
        }
        let simulations = walks.filter(\.isSimulation).count
        guard simulations <= Self.simulationLimit, walks.count - simulations <= Self.walkLimit,
              Set(walks.map(\.id)).count == walks.count, walks.allSatisfy(\.isValid) else {
            throw ArchiveError.invalidRecords
        }
        return walks.sorted { $0.startedAt > $1.startedAt }
    }

    private func save(_ walks: [WalkRecord]) throws {
        guard walks.allSatisfy(\.isValid) else { throw ArchiveError.invalidRecords }
        let data = try JSONEncoder().encode(Archive(version: Archive.currentVersion, records: walks))
        guard data.count <= Self.byteLimit else { throw ArchiveError.tooLarge }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        // Exclude the entire directory so atomic replacements stay excluded.
        var folder = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        var options: Data.WritingOptions = .atomic
        #if os(iOS)
        options.insert(.completeFileProtection)
        #endif
        try data.write(to: file, options: options)
    }
}
