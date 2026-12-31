#!/usr/bin/env python3
"""Render documentation from current SwiftUI components and synthetic data only."""
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]


def run(*args):
    return subprocess.check_output(args, cwd=ROOT, text=True).strip()


def main():
    os.environ.setdefault("DEVELOPER_DIR", "/Applications/Xcode.app/Contents/Developer")
    with tempfile.TemporaryDirectory(prefix="AgentVista-docs-") as temporary:
        stage = Path(temporary)
        app = stage / "AgentVistaDocs.app"
        executable = app / "Contents/MacOS/AgentVistaDocs"
        executable.parent.mkdir(parents=True)
        source_paths = sorted((ROOT / "Sources/AgentVista").rglob("*.swift"))
        copied = []
        for path in source_paths:
            if path.name in ("AgentVistaApp.swift", "AppDelegate.swift"):
                continue
            # Only disposable copies expose private components and state for capture.
            # Production sources and the shipping target are never modified.
            source = path.read_text()
            source = re.sub(r"\b(?:fileprivate|private)(?:\(set\))?\s+", "", source)
            source = re.sub(r"\bDate\(\)", "DocumentationFixture.now", source)
            source = source.replace("containing: .now,", "containing: DocumentationFixture.now,")
            # TimelineView otherwise evaluates plan expiry against the real clock.
            source = source.replace("at: context.date", "at: DocumentationFixture.now")
            source = source.replace("glmPlan(at: .now)", "glmPlan(at: DocumentationFixture.now)")
            destination = stage / path.name
            destination.write_text(source)
            copied.append(str(destination))
        version = re.search(r"MARKETING_VERSION\s*=\s*(\S+)",
                            (ROOT / "Config/Version.xcconfig").read_text())[1]
        info = {"CFBundleExecutable": "AgentVistaDocs", "CFBundleIdentifier": "com.ychp.AgentVista.Documentation",
                "CFBundleName": "AgentVistaDocs", "CFBundlePackageType": "APPL",
                "CFBundleShortVersionString": version, "LSUIElement": True,
                "NSPrincipalClass": "NSApplication"}
        (app / "Contents/Info.plist").write_bytes(plistlib.dumps(info))
        sdk = run("xcrun", "--sdk", "macosx", "--show-sdk-path")
        harnesses = sorted((ROOT / "script/screenshots").glob("*.swift"))
        print("Compiling current SwiftUI components for documentation…", flush=True)
        vendor = ROOT / "Sources/AgentVista/Vendor/Zstd"
        zstd_object = stage / "zstddeclib.o"
        subprocess.run(["xcrun", "clang", "-O2", "-c", str(vendor / "zstddeclib.c"),
                        "-o", str(zstd_object)], check=True)
        subprocess.run(["xcrun", "swiftc", "-I", str(vendor), "-swift-version", "6", "-sdk", sdk,
                        "-module-cache-path", str(stage / "ModuleCache"), "-parse-as-library",
                        *copied, *map(str, harnesses), str(zstd_object), "-lsqlite3", "-o", str(executable)], check=True)
        resources = app / "Contents/Resources"
        resources.mkdir()
        # Compile the same catalog as the product, including its vector menu icon.
        assets = ROOT / "Sources/AgentVista/Resources/Assets.xcassets"
        partial_info = stage / "asset-info.plist"
        subprocess.run(["xcrun", "actool", str(assets), "--compile", str(resources),
                        "--platform", "macosx", "--minimum-deployment-target", "14.0",
                        "--app-icon", "AppIcon", "--output-partial-info-plist", str(partial_info)], check=True)
        info.update(plistlib.loads(partial_info.read_bytes()))
        (app / "Contents/Info.plist").write_bytes(plistlib.dumps(info))
        output = stage / "output"
        output.mkdir()
        try:
            subprocess.run(["open", "-n", "-W", str(app), "--args", str(output)], check=True, timeout=300)
        except subprocess.TimeoutExpired as error:
            progress = output / "progress.txt"
            last_capture = progress.read_text() if progress.exists() else "尚未开始渲染"
            raise RuntimeError(f"Screenshot app timed out; last capture: {last_capture}") from error
        if not (output / "complete.json").exists():
            raise RuntimeError("Screenshot app did not finish; existing documentation images were preserved")
        captures = json.loads((output / "complete.json").read_text())
        for capture in captures:
            path = capture["path"]
            destination = ROOT / "docs/images" / path
            destination.parent.mkdir(parents=True, exist_ok=True)
            destination.write_bytes((output / path).read_bytes())
            capture["sha256"] = hashlib.sha256(destination.read_bytes()).hexdigest()
        source_hash = hashlib.sha256()
        asset_paths = sorted(path for path in assets.rglob("*") if path.is_file())
        vendor_inputs = [vendor / name for name in ("module.modulemap", "zstd.h", "zstddeclib.c")]
        for path in [*source_paths, *asset_paths, *vendor_inputs, *harnesses, ROOT / "Config/Version.xcconfig", Path(__file__)]:
            source_hash.update(str(path.relative_to(ROOT)).encode())
            source_hash.update(path.read_bytes())
        manifest = {"source_commit": run("git", "rev-parse", "HEAD"),
                    "source_sha256": source_hash.hexdigest(), "fixture_date": "2026-09-04T08:00:00Z",
                    "method": "Current SwiftUI/AppKit components, isolated documentation app, synthetic data; no live source reads",
                    "scale": 2, "captures": captures}
        (ROOT / "docs/images/manifest.json").write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + "\n")
        print(f"Exported {len(captures)} captures to docs/images/", flush=True)


if __name__ == "__main__":
    main()
