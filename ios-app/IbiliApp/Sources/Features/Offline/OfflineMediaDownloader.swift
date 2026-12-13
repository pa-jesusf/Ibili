import Foundation

/// Each track has its own durable checkpoint. A signed CDN URL is never
/// persisted as proof of a file's identity.
struct OfflineMediaDownloader {
    struct Input: Sendable {
        let name: String
        let urls: [URL]
        let encoding: String
    }
    struct Progress: Sendable {
        let bytes: Int64
        let total: Int64
        let speed: Double
        let concurrency: Int
    }
    private struct Checkpoint: Codable {
        let resource: MediaResource
        let encoding: String
        let blockSize: Int64
        var hashes: [Int64: String] = [:]
    }
    private struct Track {
        let input: Input
        let file: URL
        let manifest: URL
        var checkpoint: Checkpoint
    }
    private struct Block: Sendable {
        let track: Int
        let range: Range<Int64>
    }
    private struct Piece: Sendable {
        let block: Block
        let digest: String
        let retried: Bool
    }

    let loader: ProxyURLLoader
    let blockSize: Int64
    let automatic: Bool
    private let store = MediaByteStore.shared

    init(loader: ProxyURLLoader = .shared, blockSize: Int64 = 2 << 20, automatic: Bool) {
        self.loader = loader
        self.blockSize = min(8 << 20, max(4096, blockSize))
        self.automatic = automatic
    }

    func download(_ inputs: [Input], directory: URL, destination: URL,
                  progress: @escaping @Sendable (Progress) async -> Void) async throws -> [URL] {
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var tracks: [Track] = []
        for input in inputs {
            try Task.checkCancellation()
            let file = directory.appendingPathComponent(input.name + ".part")
            let manifest = file.appendingPathExtension("json")
            let prior = try? JSONDecoder().decode(Checkpoint.self, from: Data(contentsOf: manifest))
            let final = destination.appendingPathComponent(input.name)
            if prior != nil, !FileManager.default.fileExists(atPath: file.path),
               FileManager.default.fileExists(atPath: final.path) {
                // Interrupted between moving the media and publishing the index.
                try FileManager.default.moveItem(at: final, to: file)
            }
            let checkpoint: Checkpoint
            do {
                let probe = try await loader.raceProbe(urls: input.urls, range: 0...4095, automatic: automatic)
                guard let size = probe.totalBytes, size > 0 else { throw ProxyLoaderError.invalidRange }
                let resource = MediaResource(url: probe.winnerURL, size: size, validator: probe.validator, head: probe.data)
                await store.seed(resource, data: probe.data)
                // Without a version validator a fresh signed address alone
                // cannot prove an older tail belongs to the current file.
                if let prior, resource.validator != nil, prior.resource == resource, prior.encoding == input.encoding,
                   prior.blockSize > 0, prior.blockSize <= 8 << 20 {
                    checkpoint = prior
                } else {
                    checkpoint = Checkpoint(resource: resource, encoding: input.encoding, blockSize: blockSize)
                }
            } catch ProxyLoaderError.unsupportedRange {
                // The CDN cannot seek. Keep this separate from the ranged
                // writer so an HTTP 200 can never be appended at an offset.
                let (size, identity) = try await wholeFile(input, file: file)
                var full = Checkpoint(resource: identity, encoding: input.encoding, blockSize: blockSize)
                let reader = try FileHandle(forReadingFrom: file)
                defer { try? reader.close() }
                for offset in stride(from: Int64(0), to: size, by: Int(blockSize)) {
                    try Task.checkCancellation()
                    let length = Int(min(blockSize, size - offset))
                    guard let data = try reader.read(upToCount: length), data.count == length else {
                        throw ProxyLoaderError.invalidRange
                    }
                    full.hashes[offset] = MediaResource.digest(data)
                }
                checkpoint = full
            }
            if !FileManager.default.fileExists(atPath: file.path) {
                guard FileManager.default.createFile(atPath: file.path, contents: nil) else {
                    throw CocoaError(.fileWriteUnknown)
                }
            }
            let track = Track(input: input, file: file, manifest: manifest, checkpoint: checkpoint)
            tracks.append(track)
        }
        do {
            try await transfer(&tracks, progress: progress)
            for track in tracks { await store.unpublish(track.file) }
            try Task.checkCancellation()
            return tracks.map(\.file)
        } catch {
            for track in tracks { await store.unpublish(track.file) }
            throw error
        }
    }

    private func transfer(_ tracks: inout [Track],
                          progress: @escaping @Sendable (Progress) async -> Void) async throws {
        var todo: [Block] = []
        var completed: Int64 = 0
        let total = tracks.reduce(Int64(0)) { $0 + $1.checkpoint.resource.size }
        for index in tracks.indices {
            var track = tracks[index]
            let resource = track.checkpoint.resource
            let size = track.checkpoint.blockSize
            let handle = try FileHandle(forUpdating: track.file)
            defer { try? handle.close() }
            if try handle.seekToEnd() > UInt64(resource.size) { try handle.truncate(atOffset: UInt64(resource.size)) }
            let prior = track.checkpoint.hashes
            track.checkpoint.hashes.removeAll()
            for offset in stride(from: Int64(0), to: resource.size, by: Int(size)) {
                try Task.checkCancellation()
                let range = offset..<min(offset + size, resource.size)
                if let digest = prior[offset] {
                    try handle.seek(toOffset: UInt64(offset))
                    if let data = try handle.read(upToCount: range.count), data.count == range.count,
                       MediaResource.digest(data) == digest {
                        completed += Int64(data.count)
                        track.checkpoint.hashes[offset] = digest
                        await store.publish(resource, range: range, file: track.file, digest: digest)
                        continue
                    }
                }
                todo.append(Block(track: index, range: range))
            }
            tracks[index] = track
            try save(track)
        }
        // Interleave the first audio and video blocks, including small files.
        todo.sort { ($0.range.lowerBound, $0.track) < ($1.range.lowerBound, $1.track) }
        // Keep the desired width separate from transient playback pressure.
        var limit = 3
        var lastBytes = completed
        var lastTime = ProcessInfo.processInfo.systemUptime
        var priorSpeed: Double = 0
        var sampleTime = lastTime
        var sampleBytes = completed
        var baseline: Double = 0
        var next = 0
        var active = 0
        await progress(Progress(bytes: completed, total: total, speed: 0, concurrency: min(limit, MediaNetwork.shared.downloadLimit)))
        try await withThrowingTaskGroup(of: Piece.self) { group in
            while next < todo.count || active > 0 {
                try Task.checkCancellation()
                let maximum = min(limit, MediaNetwork.shared.downloadLimit)
                while active < maximum && next < todo.count {
                    let block = todo[next]
                    let track = tracks[block.track]
                    group.addTask(priority: .utility) { try await write(block, to: track) }
                    active += 1
                    next += 1
                }
                guard let piece = try await group.next() else { break }
                active -= 1
                let block = piece.block
                let index = block.track
                tracks[index].checkpoint.hashes[block.range.lowerBound] = piece.digest
                try save(tracks[index])
                await store.publish(tracks[index].checkpoint.resource, range: block.range,
                                    file: tracks[index].file, digest: piece.digest)
                completed += Int64(block.range.count)
                let now = ProcessInfo.processInfo.systemUptime
                let elapsed = now - lastTime
                // Measure throughput independently of UI progress. A fast
                // link can complete many pieces in one sampling interval.
                if piece.retried || now - sampleTime >= 1 {
                    let rate = Double(completed - sampleBytes) / max(now - sampleTime, 0.001)
                    if piece.retried { limit = max(1, limit / 2) }
                    else if rate > baseline * 1.1, limit < MediaNetwork.shared.downloadLimit { limit += 1 }
                    else if rate < baseline * 0.85 { limit = max(limit - 1, 1) }
                    baseline = piece.retried ? 0 : rate
                    sampleTime = now
                    sampleBytes = completed
                }
                if elapsed >= 0.4 || completed == total {
                    let speed = Double(completed - lastBytes) / max(elapsed, 0.001)
                    priorSpeed = priorSpeed == 0 ? speed : priorSpeed * 0.5 + speed * 0.5
                    await progress(Progress(bytes: completed, total: total, speed: priorSpeed, concurrency: maximum))
                    lastBytes = completed
                    lastTime = now
                }
            }
        }
        guard completed == total else { throw ProxyLoaderError.invalidRange }
        for track in tracks {
            let handle = try FileHandle(forUpdating: track.file)
            defer { try? handle.close() }
            try handle.synchronize()
            guard try handle.seekToEnd() == UInt64(track.checkpoint.resource.size) else {
                throw ProxyLoaderError.invalidRange
            }
        }
    }

    private func save(_ track: Track) throws {
        try JSONEncoder().encode(track.checkpoint).write(to: track.manifest, options: .atomic)
    }

    private func write(_ block: Block, to track: Track) async throws -> Piece {
        var attempt = 0
        let data: Data
        while true {
            try Task.checkCancellation()
            do {
                data = try await loader.read(track.checkpoint.resource, urls: track.input.urls,
                                             range: block.range, retain: false, automatic: automatic)
                break
            } catch {
                try Task.checkCancellation()
                if case ProxyLoaderError.httpStatus(let code, _) = error, [401, 403, 410].contains(code) { throw error }
                guard attempt < 2 else { throw error }
                attempt += 1
                try await Task.sleep(for: .milliseconds(350 * attempt))
            }
        }
        try Task.checkCancellation()
        let handle = try FileHandle(forWritingTo: track.file)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(block.range.lowerBound))
        try handle.write(contentsOf: data)
        return Piece(block: block, digest: MediaResource.digest(data), retried: attempt > 0)
    }

    private func wholeFile(_ input: Input, file: URL) async throws -> (Int64, MediaResource) {
        var last: Error = ProxyLoaderError.allCandidatesFailed
        for url in input.urls {
            do {
                var request = URLRequest(url: url)
                request.allHTTPHeaderFields = BiliHTTP.headers
                let (temp, response) = try await URLSession.shared.download(for: request)
                defer { try? FileManager.default.removeItem(at: temp) }
                try Task.checkCancellation()
                guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                    throw ProxyLoaderError.unexpectedResponse
                }
                let reader = try FileHandle(forReadingFrom: temp)
                defer { try? reader.close() }
                let head = try reader.read(upToCount: 4096) ?? Data()
                let size = Int64(try reader.seekToEnd())
                guard size > 0, response.expectedContentLength < 0 || response.expectedContentLength == size else {
                    throw ProxyLoaderError.invalidRange
                }
                if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
                try FileManager.default.moveItem(at: temp, to: file)
                return (size, MediaResource(url: url, size: size, validator: http.value(forHTTPHeaderField: "ETag"), head: head))
            } catch {
                try Task.checkCancellation()
                last = error
            }
        }
        throw last
    }
}
