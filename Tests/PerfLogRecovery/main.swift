extension PerfRecorder {
    static func check(_ root: URL) throws {
        let fm = FileManager.default
        let dir = root.appendingPathComponent("logs")
        let log = dir.appendingPathComponent("perf-test.jsonl")
        let session = Session(time: Date(timeIntervalSince1970: 123), machine: "test", os: "mac",
                              mode: "studio", plan: "default", step: 3, device: "test", rate: 96000, source: "Music")
        let writer = LogWriter()
        let moved = Mutex<URL?>(nil)
        writer.start(url: log, session: session) { target in moved.withLock { $0 = target } }
        writer.write(["type": "event", "name": "start"], activate: false)
        writer.flush()
        precondition(!fm.fileExists(atPath: log.path))

        func emit(_ id: String) {
            writer.write(["type": "system", "id": id], activate: true)
            writer.flush()
        }
        func verify(_ path: URL, _ ids: [String]) throws {
            let rows = try Data(contentsOf: path).split(separator: 10).map {
                try JSONSerialization.jsonObject(with: $0) as! [String: Any]
            }
            precondition(rows.count == ids.count + 2)
            precondition(rows[0]["type"] as? String == "session" && rows[0]["time"] as? Int == 123000)
            precondition(rows[0]["rate"] as? Int == 96000 && rows[0]["mode"] as? String == "studio")
            precondition(rows[1]["name"] as? String == "start")
            precondition(rows.dropFirst(2).compactMap { $0["id"] as? String } == ids)
        }

        emit("one")
        emit("two")
        try verify(log, ["one", "two"])
        try fm.removeItem(at: log)
        emit("unlink")
        try verify(log, ["unlink"])
        try fm.removeItem(at: dir)
        emit("directory")
        try verify(log, ["directory"])
        try Data().write(to: log)
        emit("truncate")
        let recovered = moved.withLock { $0! }
        try verify(recovered, ["truncate"])
        let sentinel = Data("unrelated".utf8)
        try sentinel.write(to: recovered, options: .atomic)
        emit("replacement")
        let next = moved.withLock { $0! }
        try verify(next, ["replacement"])
        let original = try Data(contentsOf: recovered)
        precondition(original == sentinel)
        try fm.removeItem(at: dir)
        try sentinel.write(to: dir)
        emit("unavailable")
        try fm.removeItem(at: dir)
        emit("retry")
        try verify(next, ["retry"])
        writer.end()
        emit("closed")
        try verify(next, ["retry"])
        // Never follow a collision at the first write of a new session.
        try fm.createSymbolicLink(at: log, withDestinationURL: next)
        writer.start(url: log, session: session) { target in moved.withLock { $0 = target } }
        writer.write(["type": "event", "name": "start"], activate: false)
        emit("collision")
        try verify(next, ["retry"])
        try verify(moved.withLock { $0! }, ["collision"])
        writer.end()
        writer.flush()
        print("PASS lazy start, append, unlink, directory removal, truncation, replacement, recovery, end, symlink collision")
    }
}
try PerfRecorder.check(URL(fileURLWithPath: CommandLine.arguments[1]))
