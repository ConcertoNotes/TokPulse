import Foundation
import CoreServices

/// Thin FSEvents wrapper. Coalesces events (latency) so a busy Claude Code session produces
/// at most one callback every couple of seconds. No polling.
public final class FileWatcher: @unchecked Sendable {
    private var stream: FSEventStreamRef?
    private let callback: ([String]) -> Void
    private let queue = DispatchQueue(label: "tokpulse.fsevents", qos: .utility)
    public private(set) var paths: [String] = []

    public init(callback: @escaping ([String]) -> Void) { self.callback = callback }

    deinit { stop() }

    public func start(paths newPaths: [String], latency: TimeInterval = 2.0) {
        let existing = newPaths.filter { FileManager.default.fileExists(atPath: $0) }.sorted()
        if existing == paths, stream != nil { return }
        stop()
        paths = existing
        guard !existing.isEmpty else { return }
        var ctx = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let cb: FSEventStreamCallback = { _, info, count, eventPaths, _, _ in
            guard let info else { return }
            let me = Unmanaged<FileWatcher>.fromOpaque(info).takeUnretainedValue()
            let arr = unsafeBitCast(eventPaths, to: NSArray.self) as? [String] ?? []
            me.callback(Array(arr.prefix(count)))
        }
        let flags = UInt32(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagNoDefer)
        stream = FSEventStreamCreate(nil, cb, &ctx, existing as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), latency, flags)
        if let stream {
            FSEventStreamSetDispatchQueue(stream, queue)
            FSEventStreamStart(stream)
        }
    }

    public func stop() {
        guard let s = stream else { return }
        FSEventStreamStop(s); FSEventStreamInvalidate(s); FSEventStreamRelease(s)
        stream = nil
    }
}
