import Foundation

@main
@MainActor
struct HistoryReplay {
    static let start = Date(timeIntervalSince1970: 1_000)

    static func main() throws {
        let walk = recording()
        let simulation = truncatedRecording()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = WalkHistory(directory: directory)
        precondition(history.records.isEmpty && history.error == nil)
        history.add(simulation)
        history.add(walk)
        history.add(simulation)
        precondition(history.records == [simulation, walk] && history.error == nil)
        let saved = WalkHistory(directory: directory)
        precondition(saved.records == history.records && saved.error == nil)
        let values = try directory.resourceValues(forKeys: [.isExcludedFromBackupKey])
        precondition(values.isExcludedFromBackup == true)

        let file = directory.appendingPathComponent("walks.json")
        let data = try Data(contentsOf: file)
        let archive = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        let rows = archive["records"] as! [[String: Any]]
        precondition(archive["version"] as? Int == 1)
        precondition(Set(rows[0].keys) == ["id", "startedAt", "isSimulation", "completed", "activeDuration",
                                           "progressMeters", "events", "longestQuiet", "truncated"])
        let timeline = rows[0]["events"] as! [[String: Any]]
        precondition(Set(timeline[0].keys) == ["cue", "offset"])

        saved.delete(walk.id)
        precondition(WalkHistory(directory: directory).records == [simulation])
        history.clear(simulated: true)
        precondition(WalkHistory(directory: directory).records.isEmpty)
        try failures(directory, file, walk, simulation)
        try pendingRecovery(directory, file, walk, simulation)
        retention(directory)
        print("Synthetic walk history replay passed")
    }

    static func recording() -> WalkRecord {
        func live() -> WalkRecorder { WalkRecorder(simulated: false, startedAt: start, now: 10) }
        let short = live()
        short.observe(progressMeters: 9.9, cue: nil, at: 11)
        short.pause(at: 39.9)
        precondition(short.finish(completed: false, at: 100) == nil)
        precondition(short.finish(completed: true, at: 101) == nil)
        precondition(live().finish(completed: true, at: 10)!.completed)
        let quiet = live().finish(completed: false, at: 40)!
        precondition(quiet.events.isEmpty && quiet.longestQuiet == 30 && !quiet.completed)
        let distance = live()
        distance.observe(progressMeters: 10, cue: nil, at: 12)
        precondition(distance.finish(completed: false, at: 12)!.longestQuiet == 2)
        let cueOnly = live()
        cueOnly.observe(progressMeters: 0, cue: .wrongWay, at: 11)
        precondition(abs(cueOnly.finish(completed: false, at: 15)!.longestQuiet - 3.685) < 0.001)

        let walk = live()
        walk.observe(progressMeters: 12, cue: .leftAhead, at: 19.5)
        walk.pause(at: 20)
        walk.pause(at: 25)
        walk.observe(progressMeters: 100, cue: .wrongWay, at: 30)
        walk.resume(at: 60)
        walk.resume(at: 61)
        walk.observe(progressMeters: 5, cue: .leftNow, at: 62)
        walk.pause(at: 64)
        let record = walk.finish(completed: false, at: 100)!
        precondition(record.activeDuration == 14 && record.progressMeters == 12)
        precondition(record.startedAt == start && !record.isSimulation && !record.completed)
        precondition(record.events.map(\.cue) == [.leftAhead, .leftNow])
        precondition(record.events.map(\.offset) == [9.5, 12] && record.longestQuiet == 9.5)
        precondition(!record.truncated && walk.finish(completed: false, at: 101) == nil)
        return record
    }

    static func truncatedRecording() -> WalkRecord {
        let walk = WalkRecorder(simulated: true, startedAt: start.addingTimeInterval(10), now: 0)
        for i in 1...WalkRecord.eventLimit {
            walk.observe(progressMeters: Double(i), cue: .rightAhead, at: Double(i))
        }
        let end = Double(WalkRecord.eventLimit)
        walk.observe(progressMeters: end, cue: .rightNow, at: end + 10)
        walk.observe(progressMeters: end, cue: .arrival, at: end + 25)
        let record = walk.finish(completed: true, at: end + 27)!
        precondition(record.isSimulation && record.completed && record.activeDuration == end + 27)
        precondition(record.truncated && record.events.count == WalkRecord.eventLimit)
        precondition(record.events.last?.offset == end && abs(record.longestQuiet - 14.695) < 0.001)
        return record
    }

    static func failures(_ directory: URL, _ file: URL, _ walk: WalkRecord, _ simulation: WalkRecord) throws {
        let legacy = try JSONEncoder().encode([walk])
        try legacy.write(to: file)
        let history = WalkHistory(directory: directory)
        let original = try Data(contentsOf: file)
        precondition(history.records == [walk] && original == legacy)
        history.add(simulation)
        let migrated = try Data(contentsOf: file)
        let object = try JSONSerialization.jsonObject(with: migrated) as! [String: Any]
        precondition(object["version"] as? Int == 1 && history.records == [simulation, walk])

        let duplicate = try JSONEncoder().encode([walk, walk])
        var invalid = object
        var rows = invalid["records"] as! [[String: Any]]
        rows[1]["activeDuration"] = 1
        invalid["records"] = rows
        let inconsistent = try JSONSerialization.data(withJSONObject: invalid)
        let oversized = Data("[]".utf8) + Data(repeating: 0x20, count: 1_048_576)
        let future = Data(#"{"version":2,"records":[]}"#.utf8)
        for damaged in [Data(), Data("{".utf8), future, duplicate, inconsistent, oversized] {
            try damaged.write(to: file)
            history.delete(walk.id)
            precondition(history.error != nil && history.records == [simulation, walk])
            let reopened = WalkHistory(directory: directory)
            precondition(reopened.error != nil)
            reopened.add(walk)
            reopened.clear(simulated: false)
            let preserved = try Data(contentsOf: file)
            precondition(reopened.error != nil && preserved == damaged)
        }
        try migrated.write(to: file)
        if getuid() != 0 {
            let readable = WalkHistory(directory: directory)
            precondition(readable.error == nil)
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
            readable.clear(simulated: false)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            let preserved = try Data(contentsOf: file)
            precondition(readable.error != nil && readable.records == [simulation, walk] && preserved == migrated)
        }
        history.clear(simulated: false)
        precondition(history.error == nil && history.records == [simulation])
        history.clear(simulated: true)
    }

    static func pendingRecovery(_ directory: URL, _ file: URL, _ walk: WalkRecord, _ simulation: WalkRecord) throws {
        var unlocked = true
        let history = WalkHistory(directory: directory) { unlocked }
        history.add(walk)
        let original = try Data(contentsOf: file)
        unlocked = false
        history.add(simulation)
        history.add(simulation)
        history.flushPending()
        precondition(history.records == [walk] && history.error == nil)

        unlocked = true
        if getuid() != 0 {
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
            history.flushPending()
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            let preserved = try Data(contentsOf: file)
            precondition(history.error != nil && history.records == [walk] && preserved == original)
        }
        history.flushPending()
        precondition(history.error == nil && history.records == [simulation, walk])
        let reopened = WalkHistory(directory: directory)
        precondition(reopened.records == [simulation, walk])
        reopened.delete(simulation.id)
        history.flushPending()
        precondition(WalkHistory(directory: directory).records == [walk])

        // A successful delete or clear before retry must also cancel matching arrivals.
        let survivor = WalkRecorder(simulated: false, startedAt: start, now: 0).finish(completed: true, at: 5)!
        unlocked = false
        history.add(walk)
        history.add(simulation)
        history.add(survivor)
        unlocked = true
        let future = Data(#"{"version":2,"records":[]}"#.utf8)
        try future.write(to: file)
        history.flushPending()
        let preserved = try Data(contentsOf: file)
        precondition(history.error != nil && preserved == future)
        try original.write(to: file)
        history.delete(walk.id)
        history.clear(simulated: true)
        history.flushPending()
        precondition(history.error == nil && WalkHistory(directory: directory).records == [survivor])
        history.clear(simulated: false)
    }

    static func retention(_ directory: URL) {
        let history = WalkHistory(directory: directory)
        for i in 0..<52 {
            for simulated in [true, false] {
                let walk = WalkRecorder(simulated: simulated, startedAt: start.addingTimeInterval(Double(i)), now: 0)
                history.add(walk.finish(completed: true, at: 5)!)
            }
        }
        let saved = WalkHistory(directory: directory)
        precondition(history.error == nil && saved.records == history.records)
        let live = saved.records.filter { !$0.isSimulation }
        let simulations = saved.records.filter(\.isSimulation)
        precondition(live.count == 50 && live.last?.startedAt == start.addingTimeInterval(2))
        precondition(simulations.count == 20 && simulations.last?.startedAt == start.addingTimeInterval(32))
        saved.clear(simulated: false)
        precondition(WalkHistory(directory: directory).records == simulations)
    }
}
