#!/usr/bin/env python3
"""Build and run the pure-Swift ERP180 host invariants on macOS."""
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / "SimpleVisionGallery" / "Gallery" / "ExperimentalSharp"

with tempfile.TemporaryDirectory(prefix="erp180-host-") as temp:
    build = Path(temp)
    (build / ".delete").touch()
    binary = build / "ERP180HostTests"
    sources = sorted(SOURCE.glob("*.swift"))
    command = [
        "swiftc",
        "-O",
        *map(str, sources),
        str(ROOT / "tests" / "ERP180HostTests.swift"),
        "-o",
        str(binary),
    ]
    subprocess.run(command, cwd=ROOT, check=True)
    subprocess.run([str(binary)], cwd=ROOT, check=True)
