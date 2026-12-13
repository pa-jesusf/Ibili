"""Run after tools/test_performance_host.sh. Set up an isolated 1 MiB/s per-request CDN."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import subprocess
import threading
import time

ROOT = Path(__file__).resolve().parents[1]
HOST = ROOT / 'build/performance-host'
MIB = 1 << 20


class RangedStream(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'

    def log_message(self, *args):
        pass

    def do_GET(self):
        start, end = map(int, self.headers['Range'][6:].split('-'))
        length = end + 1 - start
        self.send_response(206)
        self.send_header('Content-Range', f'bytes {start}-{end}/{36 * MIB}')
        self.send_header('Content-Length', str(length))
        self.send_header('ETag', '"v1"')
        self.end_headers()
        started = time.monotonic()
        for pos in range(0, length, 65536):
            size = min(65536, length - pos)
            time.sleep(max(0, started + (pos + size) / MIB - time.monotonic()))
            self.wfile.write(b'*' * size)


if __name__ == '__main__':
    exe = HOST / 'download-benchmark'
    subprocess.run(['xcrun', 'swiftc', '-swift-version', '5', '-parse-as-library',
                    '-I', HOST, '-I', ROOT / 'core/rust/crates/ibili_ffi/include',
                    '-L', HOST, '-lIbili', '-Xlinker', '-rpath', '-Xlinker', HOST,
                    ROOT / 'tools/performance-host/DownloadBenchmark.swift', '-o', exe], check=True)
    with ThreadingHTTPServer(('127.0.0.1', 0), RangedStream) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            subprocess.run([exe, f'http://127.0.0.1:{server.server_port}/video'], check=True)
        finally:
            server.shutdown()
