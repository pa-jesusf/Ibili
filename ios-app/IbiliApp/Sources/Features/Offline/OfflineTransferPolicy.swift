import Foundation
import os

/// Transport bytes determine the rate. Only blocks persisted in the manifest
/// advance download progress. Memory hits and resumed blocks cost no bandwidth.
final class OfflineTransferMeter: Sendable {
    private struct State {
        var received: Int64 = 0
        var verified: Int64
        var active = 0
        var samples: [(time: TimeInterval, bytes: Int64)]
    }

    private let state: OSAllocatedUnfairLock<State>
    private let total: Int64

    init(total: Int64, verified: Int64, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        self.total = total
        state = .init(initialState: State(verified: verified, samples: [(now, 0)]))
    }

    func receive(_ count: Int) {
        state.withLock { $0.received += Int64(count) }
    }

    func update(verified: Int64, active: Int) {
        state.withLock {
            $0.verified = verified
            $0.active = active
        }
    }

    func sample(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> OfflineMediaDownloader.Progress {
        state.withLock { state in
            state.samples.append((now, state.received))
            while state.samples.count > 1 && now - state.samples[0].time > 3 {
                state.samples.removeFirst()
            }
            let first = state.samples[0]
            let elapsed = now - first.time
            let speed = elapsed > 0 ? Double(state.received - first.bytes) / elapsed : 0
            return .init(bytes: state.verified, total: total, speed: speed, concurrency: state.active)
        }
    }

    func report(untilCancelled progress: @escaping @Sendable (OfflineMediaDownloader.Progress) async -> Void) async {
        while !Task.isCancelled {
            await progress(sample())
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
        }
    }
}

/// A burst of retries from the same batch should reduce the width only once.
/// The live playback and data usage budget always wins over the desired width.
struct OfflineDownloadWindow {
    private var desired = MediaNetwork.Mode.wifi.downloadLimit
    private var lastBackoff: TimeInterval = -.infinity
    private var clean = 0

    func limit(budget: Int) -> Int { min(desired, budget) }

    mutating func completed(retried: Bool, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        if retried {
            clean = 0
            guard now - lastBackoff >= 3 else { return }
            desired = max(1, desired / 2)
            lastBackoff = now
        } else if desired < MediaNetwork.Mode.wifi.downloadLimit && now - lastBackoff >= 3 {
            clean += 1
            if clean >= desired {
                desired += 1
                clean = 0
            }
        }
    }
}
