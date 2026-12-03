#!/usr/bin/env python3
"""Assemble a Windows 11 x64 validation ZIP from a verified runtime and cross-built app."""

import argparse
import hashlib
from pathlib import Path, PurePosixPath
import struct
from zipfile import ZIP_DEFLATED, BadZipFile, ZipFile


MAIN_CLASS = "com.memolight.desktop.MainKt"
LAUNCHER = rf"""@echo off
setlocal
set "APP_ROOT=%~dp0"
start "" "%APP_ROOT%runtime\bin\javaw.exe" -Dfile.encoding=UTF-8 "-Dcompose.application.resources.dir=%APP_ROOT%app" -cp "%APP_ROOT%app\*" {MAIN_CLASS}
"""


def digest(path):
    value = hashlib.sha256()
    with path.open("rb") as source:
        for chunk in iter(lambda: source.read(1 << 20), b""):
            value.update(chunk)
    return value.hexdigest()


def is_x64_pe(header):
    if header[:2] != b"MZ" or len(header) < 64:
        return False
    offset, = struct.unpack_from("<I", header, 60)
    return header[offset:offset + 6] == b"PE\0\0\x64\x86"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, required=True, help="stagePortableWindows app output")
    parser.add_argument("--bridge", type=Path, required=True, help="self-contained NearbyBridge.exe")
    parser.add_argument("--runtime", type=Path, required=True, help="Temurin Windows x64 JRE ZIP")
    parser.add_argument("--runtime-sha256", required=True)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    if digest(args.runtime) != args.runtime_sha256.lower():
        parser.error("invalid JRE SHA-256")
    with args.bridge.open("rb") as stream:
        if not is_x64_pe(stream.read(65536)):
            parser.error("expected x64 Bluetooth bridge")
    jars = sorted(args.app.glob("*.jar"))
    app_jar = args.app / "windows.jar"
    if not app_jar.is_file() or not any("awt-runtime-windows-x64" in item.name for item in jars):
        parser.error("expected the Windows desktop classpath")
    try:
        with ZipFile(app_jar) as app:
            app.getinfo(MAIN_CLASS.replace(".", "/") + ".class")
    except KeyError:
        parser.error("Windows desktop JAR is missing the launcher class; run :windows:stagePortableWindows again")
    except BadZipFile:
        parser.error("invalid Windows desktop JAR")

    with ZipFile(args.runtime) as runtime:
        entries = [PurePosixPath(item.filename) for item in runtime.infolist() if not item.is_dir()]
        if not entries or any(
            entry.is_absolute() or len(entry.parts) < 2 or ".." in entry.parts or "\\" in str(entry)
            for entry in entries
        ) or len({entry.parts[0] for entry in entries}) != 1:
            parser.error("unexpected JRE layout")
        javaw = f"{entries[0].parts[0]}/bin/javaw.exe"
        with runtime.open(javaw) as stream:
            if not is_x64_pe(stream.read(65536)):
                parser.error("expected x64 JVM launcher")

        args.output.parent.mkdir(parents=True, exist_ok=True)
        with ZipFile(args.output, "x", ZIP_DEFLATED, compresslevel=3) as archive:
            archive.writestr("Memolight.cmd", LAUNCHER.replace("\n", "\r\n"))
            archive.write(args.bridge, "app/NearbyBridge.exe")
            for jar in jars:
                archive.write(jar, "app/" + jar.name)
            for entry in entries:
                archive.writestr("runtime/" + str(PurePosixPath(*entry.parts[1:])), runtime.read(str(entry)))
    print(args.output)


if __name__ == "__main__":
    main()
