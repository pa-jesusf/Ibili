"""Compare two Git snapshots on macOS. No app, network or working tree edits."""
import argparse
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]


def source(revision, relative):
    path = f"ios-app/IbiliApp/Sources/{relative}.swift"
    return subprocess.check_output(["git", "show", f"{revision}:{path}"], cwd=ROOT, text=True)


def definitions(before, after):
    dto = source(after, "Bridge/DTOs/PlaybackDTOs")
    yield dto[dto.index("public struct DanmakuItemDTO"):dto.index("public struct DanmakuTrackDTO")]
    old = source(before, "Features/Player/DanmakuCanvasView")
    merge = old[old.index("private static func mergingSortedDanmaku("):]
    yield "enum OriginalTimeline {\n" + merge.replace("private static", "static", 1)
    yield source(after, "Features/Player/DanmakuTimeline")
    image = "DesignSystem/ImageDiskCache"
    key = next(line.strip() for line in source(before, image).splitlines()
               if "let key = SHA256.hash(" in line)
    yield "func originalKey(_ url: URL) -> String {\n" + key + "\nreturn key\n}"
    yield source(after, image)
    rows = "DesignSystem/Lists/CollectionItemState"
    yield source(before, rows).replace("struct CollectionItemState", "struct OriginalCollectionItemState")
    yield source(after, rows)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--before", default="9faccbd")
    parser.add_argument("--after", default="HEAD")
    args = parser.parse_args()
    driver = (ROOT / "tools/performance-host/HotPathBenchmark.swift").read_text()
    with tempfile.TemporaryDirectory() as directory:
        main = Path(directory) / "main.swift"
        main.write_text("\n".join(definitions(args.before, args.after)) + "\n" + driver)
        binary = Path(directory) / "measure"
        subprocess.run(["xcrun", "swiftc", "-O", "-swift-version", "5", main, "-o", binary], check=True)
        subprocess.run([binary], check=True)
