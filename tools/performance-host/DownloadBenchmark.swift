import Foundation
@testable import Ibili

@main
enum DownloadBenchmark {
    static func main() async throws {
        let url = URL(string: CommandLine.arguments[1])!
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let network = MediaNetwork.shared
        try await Task.sleep(for: .milliseconds(400))
        print("mode", network.mode, "limit", network.downloadLimit)
        let started = ProcessInfo.processInfo.systemUptime
        let size = 36 << 20
        let files = try await OfflineMediaDownloader(automatic: true).download(
            [.init(name: "video", urls: [url], encoding: "test")], directory: root, destination: root
        ) { p in
            print(String(format: "%.2fs %.2f MiB %.2f MiB/s width %d",
                         ProcessInfo.processInfo.systemUptime - started, Double(p.bytes) / 1048576,
                         p.speed / 1048576, p.concurrency))
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        let output = try Data(contentsOf: files[0], options: .mappedIfSafe)
        precondition(output == Data(repeating: 42, count: size))
        print(String(format: "verified in %.2fs, %.2f MiB/s", elapsed, 36 / elapsed))
    }
}
