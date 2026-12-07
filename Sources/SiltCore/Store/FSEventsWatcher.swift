import CoreServices
import Foundation

/// Debounced macOS `FSEvents` directory watcher that coalesces dirty directories
/// over a configurable window (default 1.5s) for incremental rescanning.
public final class FSEventsWatcher: @unchecked Sendable {
    private let roots: [String]
    private let debounceSeconds: Double
    private let queue: DispatchQueue
    private let stateLock = NSLock()

    private var stream: FSEventStreamRef?
    private var dirtyDirectories: Set<String> = []
    private var debounceWorkItem: DispatchWorkItem?
    private var continuation: AsyncStream<Set<String>>.Continuation?
    private var isRunning: Bool = false

    public init(roots: [String], debounceSeconds: Double = 1.5) {
        self.roots = roots.map { DarwinBridge.canonicalPath(for: ($0 as NSString).expandingTildeInPath) }
        self.debounceSeconds = max(0.05, debounceSeconds)
        self.queue = DispatchQueue(label: "io.github.silt.fsevents.watcher", qos: .utility)
    }

    deinit {
        stop()
    }

    public func events() -> AsyncStream<Set<String>> {
        AsyncStream { continuation in
            self.start(continuation: continuation)
            continuation.onTermination = { [weak self] _ in
                self?.stop()
            }
        }
    }

    private func start(continuation: AsyncStream<Set<String>>.Continuation) {
        guard !roots.isEmpty else {
            continuation.finish()
            return
        }

        stateLock.lock()
        if isRunning {
            stateLock.unlock()
            return
        }
        self.continuation = continuation
        self.isRunning = true
        stateLock.unlock()

        let cfPaths = roots as CFArray
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )

        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagUseCFTypes |
            kFSEventStreamCreateFlagFileEvents |
            kFSEventStreamCreateFlagNoDefer |
            kFSEventStreamCreateFlagWatchRoot
        )

        let callback: FSEventStreamCallback = { _, info, numEvents, eventPaths, eventFlags, _ in
            guard let info else { return }
            let watcher = Unmanaged<FSEventsWatcher>.fromOpaque(info).takeUnretainedValue()
            guard let cfArray = unsafeBitCast(eventPaths, to: CFArray?.self) else { return }
            let count = min(numEvents, CFArrayGetCount(cfArray))
            var dirs: [String] = []
            dirs.reserveCapacity(count)

            for idx in 0..<count {
                guard let rawPtr = CFArrayGetValueAtIndex(cfArray, idx) else { continue }
                let cfStr = unsafeBitCast(rawPtr, to: CFString.self)
                let path = cfStr as String
                let flag = eventFlags[idx]
                let isDir = (flag & FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir)) != 0
                let dirPath = isDir ? path : (path as NSString).deletingLastPathComponent
                if !dirPath.isEmpty {
                    dirs.append(dirPath)
                }
            }
            watcher.enqueueDirtyDirectories(dirs)
        }

        guard let createdStream = FSEventStreamCreate(
            kCFAllocatorDefault,
            callback,
            &context,
            cfPaths,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.25,
            flags
        ) else {
            stop()
            return
        }

        stateLock.lock()
        self.stream = createdStream
        stateLock.unlock()

        FSEventStreamSetDispatchQueue(createdStream, queue)
        FSEventStreamStart(createdStream)
    }

    private func enqueueDirtyDirectories(_ dirs: [String]) {
        guard !dirs.isEmpty else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.flushDirtyDirectories()
        }

        stateLock.lock()
        guard isRunning else {
            stateLock.unlock()
            return
        }
        for d in dirs {
            dirtyDirectories.insert(d)
        }
        let previousWork = debounceWorkItem
        debounceWorkItem = work
        stateLock.unlock()

        previousWork?.cancel()
        queue.asyncAfter(deadline: .now() + debounceSeconds, execute: work)
    }

    private func flushDirtyDirectories() {
        stateLock.lock()
        let batch = dirtyDirectories
        dirtyDirectories.removeAll(keepingCapacity: true)
        debounceWorkItem = nil
        let cont = continuation
        stateLock.unlock()

        if !batch.isEmpty {
            cont?.yield(batch)
        }
    }

    public func stop() {
        stateLock.lock()
        let s = stream
        let w = debounceWorkItem
        let c = continuation
        stream = nil
        debounceWorkItem = nil
        continuation = nil
        dirtyDirectories.removeAll()
        isRunning = false
        stateLock.unlock()

        w?.cancel()
        if let s {
            FSEventStreamStop(s)
            FSEventStreamInvalidate(s)
            FSEventStreamRelease(s)
        }
        c?.finish()
    }
}
