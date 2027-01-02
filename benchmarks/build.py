#!/usr/bin/env python3
"""Fetch pinned upstreams/toolchain into .bench-cache and build benchmark binaries."""
import argparse
import hashlib
import re
import json
import platform
import shutil
import subprocess
import tarfile
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CACHE = ROOT / ".bench-cache"
PINS = {
    "libxev": ("https://github.com/mitchellh/libxev.git", "9ce8e8e6ff89e583258a7f8e7adeeeaeae8611bf"),
    "zio": ("https://github.com/lalinsky/zio.git", "b3475afacc7674f01842a9b1e7499f0976972f22"),
}
ZIG_VERSION = (ROOT / ".zigversion").read_text().strip()
ZIG16_URL = "https://ziglang.org/download/0.16.0/zig-x86_64-linux-0.16.0.tar.xz"
ZIG16_SHA = "70e49664a74374b48b51e6f3fdfbf437f6395d42509050588bd49abe52ba3d00"


def output(*args):
    return subprocess.check_output(args, cwd=ROOT, text=True).strip()


def run(args):
    print("+", " ".join(map(str, args)), flush=True)
    subprocess.run(args, cwd=ROOT, check=True)


def sha(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--zig", default="zig")
    parser.add_argument("--zig-zio", help="Zig compiler for the pinned zio revision; defaults to --zig")
    parser.add_argument("--zig016", help="Existing Zig 0.16 binary; otherwise download the pinned official Linux x86_64 build")
    parser.add_argument("--allow-zig-version-mismatch", action="store_true",
                        help="Allow the explicitly selected --zig compiler to differ from .zigversion")
    parser.add_argument("--baseline-ref", help="Also build a zigexec baseline commit in isolated cache storage for interleaved comparison")
    parser.add_argument("--baseline-snapshot", type=Path, help="Use a saved zigexec-echo + build.json pair as baseline (including uncommitted optimizations)")
    parser.add_argument("--structured-snapshot", type=Path, help="Also compare a saved implementation with structured task ownership, as structured-echo")
    parser.add_argument("--libxev-pair", action="store_true", help="Build plaintext zigexec and libxev with LLVM and libc, without zio")
    parser.add_argument("--zigexec-only", action="store_true", help="Build the current server, baseline, and load client only")
    args = parser.parse_args()
    if args.libxev_pair and (args.zigexec_only or args.baseline_ref or args.baseline_snapshot or args.structured_snapshot):
        parser.error("--libxev-pair builds only the two current servers")
    build_zio = not (args.zigexec_only or args.libxev_pair)
    dependencies = {name: pin for name, pin in PINS.items()
                    if not args.zigexec_only and (name != "zio" or build_zio)}
    if args.baseline_ref and args.baseline_snapshot:
        parser.error("choose a baseline ref or snapshot, not both")
    CACHE.mkdir(exist_ok=True)
    if platform.system() != "Linux" or platform.machine() != "x86_64":
        parser.error("this benchmark currently targets Linux x86_64")
    zig = str(Path(shutil.which(args.zig) or args.zig).resolve())
    selected_zig_version = output(zig, "version")
    if selected_zig_version != ZIG_VERSION and not args.allow_zig_version_mismatch:
        parser.error(f"zigexec/zio benchmark requires {ZIG_VERSION}; pass --allow-zig-version-mismatch to test another compiler")
    zig_zio = str(Path(shutil.which(args.zig_zio) or args.zig_zio).resolve()) if args.zig_zio else zig
    if not args.zigexec_only:
        for name, (url, commit) in dependencies.items():
            repo = CACHE / name
            if not repo.exists():
                run(["git", "init", str(repo)])
                run(["git", "-C", str(repo), "remote", "add", "origin", url])
            if output("git", "-C", str(repo), "status", "--porcelain"):
                raise RuntimeError(f"refusing to modify dirty dependency {repo}")
            if subprocess.run(["git", "-C", str(repo), "cat-file", "-e", commit], capture_output=True).returncode:
                run(["git", "-C", str(repo), "fetch", "--depth=1", "origin", commit])
            run(["git", "-C", str(repo), "checkout", "--detach", commit])
        zig16 = Path(args.zig016).resolve() if args.zig016 else CACHE / "zig-x86_64-linux-0.16.0/zig"
        if not zig16.exists() and not args.zig016:
            archive = CACHE / "zig-0.16.0.tar.xz"
            if not archive.exists():
                print(f"Downloading {ZIG16_URL}", flush=True)
                with urllib.request.urlopen(ZIG16_URL, timeout=180) as source, archive.open("wb") as dest:
                    shutil.copyfileobj(source, dest)
            if sha(archive) != ZIG16_SHA:
                raise RuntimeError(f"checksum mismatch: remove {archive} and retry")
            with tarfile.open(archive) as tar:
                tar.extractall(CACHE, filter="data")
        if output(str(zig16), "version") != "0.16.0":
            parser.error("libxev requires Zig 0.16.0")
    commands = []

    def compile_server(name, compiler, source, imports, libc=False, backend=("-fllvm",)):
        command = [str(compiler), "build-exe", *backend] + (["-lc"] if libc else [])
        if args.libxev_pair:
            command.append("-fstrip")
        command += ["--dep", imports[0][0]]
        command += ["-O", "ReleaseFast", "-mcpu=native", f"-Mroot={source}"]
        for module, deps, path in imports:
            for dep in deps:
                command += ["--dep", dep]
            command += ["-O", "ReleaseFast", "-mcpu=native", f"-M{module}={path}"]
        command += [f"-femit-bin={CACHE / name}"]
        run(command)
        commands.append(command)

    if args.libxev_pair:
        options = CACHE / "plaintext.zig"
        options.write_text("pub const tls = false;\n")
        compile_server("zigexec-echo", zig, "examples/async_echo.zig", [
            ("zigexec", ["zigexec_options"], "src/root.zig"),
            ("zigexec_options", [], str(options)),
        ], libc=True)
    else:
        install = CACHE / "zigexec-network"
        command = [zig, "build", "-Doptimize=ReleaseFast", "-Dcpu=native", "--prefix", str(install)]
        run(command)
        commands.append(command)
        shutil.copy2(install / "bin" / "zigexec-async-echo", CACHE / "zigexec-echo")
    baseline = None
    if args.baseline_ref:
        commit = output("git", "rev-parse", "--verify", args.baseline_ref + "^{commit}")
        if not re.fullmatch(r"[0-9a-f]{40}", commit):
            raise RuntimeError("invalid baseline commit")
        destination = CACHE / "baseline" / commit
        paths = output("git", "ls-tree", "-r", "--name-only", commit, "--", "src", "examples").splitlines()
        hashes = {}
        for relative in paths:
            path = destination / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(subprocess.check_output(["git", "show", f"{commit}:{relative}"], cwd=ROOT))
            hashes[relative] = sha(path)
        compile_server("baseline-echo", zig, destination / "examples/tcp_echo.zig",
                       [("zigexec", [], destination / "src/root.zig")],
                       backend=("-fllvm", "-fno-lld", "-fnew-linker"))
        baseline = {"commit": commit, "source_sha256": hashes}
    elif args.baseline_snapshot:
        saved = json.loads((args.baseline_snapshot / "build.json").read_text())
        binary = args.baseline_snapshot / "zigexec-echo"
        if sha(binary) != saved["binary_sha256"]["zigexec-echo"]:
            raise RuntimeError("baseline snapshot binary differs from its manifest")
        shutil.copy2(binary, CACHE / "baseline-echo")
        baseline = {"snapshot": str(args.baseline_snapshot), "build": saved}
    structured = None
    if args.structured_snapshot:
        saved = json.loads((args.structured_snapshot / "build.json").read_text())
        binary = args.structured_snapshot / "zigexec-echo"
        if sha(binary) != saved["binary_sha256"]["zigexec-echo"]:
            raise RuntimeError("structured snapshot binary differs from its manifest")
        shutil.copy2(binary, CACHE / "structured-echo")
        structured = {"snapshot": str(args.structured_snapshot), "build": saved}
    if not args.zigexec_only:
        compile_server("libxev-echo", zig16, "benchmarks/libxev_echo.zig", [("xev", [], ".bench-cache/libxev/src/main.zig")], libc=True)
    if build_zio:
        compile_server("zio-echo", zig_zio, "benchmarks/zio_echo.zig", [
            ("zio", ["zio_options"], ".bench-cache/zio/src/zio.zig"),
            ("zio_options", [], "benchmarks/zio_options.zig"),
        ], libc=True)
    command = ["gcc", "-std=c11", "-O3", "-march=native", "-Wall", "-Wextra", "-Werror", "benchmarks/echo_load.c", "-o", str(CACHE / "echo-load")]
    run(command)
    commands.append(command)
    echo_sources = ["examples/async_echo.zig", "examples/echo_support.zig"]
    sources = sorted((ROOT / "src").rglob("*.zig")) + [ROOT / path for path in [*echo_sources, "build.zig", "build.zig.zon", "src/net/openssl.h"]] + sorted((ROOT / "benchmarks").glob("*.zig")) + [ROOT / "benchmarks/echo_load.c"]
    compilers = {"zigexec": selected_zig_version, "client": output("gcc", "--version").splitlines()[0]}
    if "libxev" in dependencies:
        compilers["libxev"] = output(str(zig16), "version")
    if build_zio:
        compilers["zio"] = output(zig_zio, "version")
    binaries = ["zigexec-echo", "echo-load", *(f"{name}-echo" for name in dependencies)]
    if baseline:
        binaries.append("baseline-echo")
    if structured:
        binaries.append("structured-echo")
    manifest = {
        "baseline": baseline,
        "structured": structured,
        "libxev_pair": args.libxev_pair,
        "zigexec_commit": output("git", "rev-parse", "HEAD"),
        "zigexec_diff": output("git", "diff", "--", "src", *echo_sources, "build.zig", "build.zig.zon"),
        "zigexec_untracked_sources": {p: (ROOT / p).read_text() for p in output("git", "ls-files", "--others", "--exclude-standard", "--", "src", *echo_sources, "build.zig", "build.zig.zon").splitlines()},
        "dependencies": {name: {"url": url, "commit": commit} for name, (url, commit) in dependencies.items()},
        "compilers": compilers,
        "commands": commands,
        "source_sha256": {str(p.relative_to(ROOT)): sha(p) for p in sources},
        "binary_sha256": {name: sha(CACHE / name) for name in binaries},
    }
    (CACHE / "build.json").write_text(json.dumps(manifest, indent=2) + "\n")


if __name__ == "__main__":
    main()
