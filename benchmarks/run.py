#!/usr/bin/env python3
"""Linux loopback TCP benchmark; run build.py first. No third-party Python modules."""
import argparse
import concurrent.futures
import contextlib
import datetime
import hashlib
import json
import math
import os
import platform
import random
import re
import select
import socket
import statistics
import struct
import subprocess
import threading
import time
from collections import Counter, defaultdict
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CACHE = ROOT / ".bench-cache"
LIBRARIES = ["zigexec", "libxev", "zio"]
LIBXEV_PAIR = ["zigexec-flags0", "libxev", "zigexec"]
PIPELINE_MODES = ["zigexec-serial", "zigexec-queued", "zigexec-pooled"]
SCENARIOS = [(64, 1), (64, 32), (64, 256), (4096, 1), (4096, 32), (16384, 32)]


def ready_line(process, timeout=20):
    ready, _, _ = select.select([process.stdout], [], [], timeout)
    if not ready:
        raise RuntimeError(f"process {process.pid} startup timed out")
    line = process.stdout.readline()
    if not line:
        raise RuntimeError(f"process {process.pid} exited during startup")
    return line.strip()


def stop(process):
    if process.poll() is None:
        process.terminate()
        try:
            process.wait(timeout=3)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait()
    for stream in (process.stdin, process.stdout, process.stderr):
        if stream:
            stream.close()


def server_binary(library):
    return "zigexec" if library in (*PIPELINE_MODES, "zigexec-flags0") else library


@contextlib.contextmanager
def server(library, cpu, server_args=()):
    binary = server_binary(library)
    mode_args = {"zigexec-queued": ["--queued"], "zigexec-pooled": ["--pooled"],
                 "zigexec-flags0": ["--no-defer-taskrun"]}.get(library, [])
    process = subprocess.Popen(
        ["taskset", "-c", str(cpu), str(CACHE / f"{binary}-echo"), "0", *mode_args, *server_args],
        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
    )
    try:
        line = ready_line(process)
        match = re.fullmatch(r"listening on 127\.0\.0\.1:(\d+)", line)
        if not match:
            raise RuntimeError(f"{library}: unexpected startup output {line!r}")
        yield process, int(match[1])
    finally:
        stop(process)


def receive_exact(sock, count):
    data = bytearray()
    while len(data) < count:
        part = sock.recv(count - len(data))
        if not part:
            raise RuntimeError("unexpected EOF")
        data.extend(part)
    return data


def verify(library, cpu, server_args=()):
    """Same correctness gates for all servers; never time invalid echoes."""
    with server(library, cpu, server_args) as (process, port):
        def connect():
            return socket.create_connection(("127.0.0.1", port), timeout=10)

        payload = bytes(range(256)) * 4096 + b"tail\x00\xff"
        with connect() as client:
            def send_fragments():
                for i in range(0, len(payload), 7919):
                    client.sendall(payload[i:i + 7919])
                client.shutdown(socket.SHUT_WR)

            with concurrent.futures.ThreadPoolExecutor(max_workers=1) as executor:
                sent = executor.submit(send_fragments)
                if receive_exact(client, len(payload)) != payload or client.recv(1) != b"":
                    raise RuntimeError("fragmented/half-close echo mismatch")
                sent.result(timeout=10)
        barrier = threading.Barrier(32, timeout=10)
        with connect() as idle:
            def exchange(index):
                data = bytes([index]) * (20000 + index * 997)
                with connect() as client:
                    client.sendall(data)
                    if receive_exact(client, len(data)) != data:
                        raise RuntimeError("concurrent echo mismatch")
                    barrier.wait()
                    client.shutdown(socket.SHUT_WR)
                    if client.recv(1) != b"":
                        raise RuntimeError("expected EOF")

            with concurrent.futures.ThreadPoolExecutor(max_workers=32) as executor:
                list(executor.map(exchange, range(32)))
            with connect() as reset:
                reset.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
                reset.sendall(b"reset" * 4096)
            idle.sendall(b"alive")
            if receive_exact(idle, 5) != b"alive":
                raise RuntimeError("idle connection failed")
        with connect() as client:
            client.sendall(b"reconnected")
            if receive_exact(client, 11) != b"reconnected":
                raise RuntimeError("reconnect failed")
        if process.poll() is not None:
            raise RuntimeError("server exited during verification")
    print(f"verified {library}: binary data, 1 MiB fragmentation, half-close, 32 clients + idle, reset/reconnect", flush=True)


def drained(process, *, reset=False):
    output, _ = process.communicate(timeout=10)
    if process.returncode or (not reset and output) or (reset and "session error:" not in output):
        raise RuntimeError(f"unexpected server exit {process.returncode}: {output!r}")


def verify_lifecycle(library, cpu, options):
    def connect():
        return socket.create_connection(("127.0.0.1", port), timeout=5)

    def ping(sock):
        sock.sendall(b"ping")
        if receive_exact(sock, 4) != b"ping":
            raise RuntimeError("echo mismatch")

    # Only one permit. An RST must report a session error and release admission.
    with server(library, cpu, [*options, "--sessions", "2", "--max-connections", "1"]) as (process, port):
        with connect() as first, connect() as second:
            ping(first)
            second.sendall(b"next")
            if select.select([second], [], [], .05)[0]:
                raise RuntimeError("connection limit not enforced")
            first.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
            first.close()
            if receive_exact(second, 4) != b"next":
                raise RuntimeError("failed to resume admission after reset")
            second.shutdown(socket.SHUT_WR)
            if second.recv(1):
                raise RuntimeError("expected EOF")
        drained(process, reset=True)

    # Hold established reads open. The last accept requests scope cancellation
    # while all earlier peers are still connected. Never let SIGTERM count as a drain.
    with server(library, cpu, [*options, "--sessions", "9", "--cancel-on-last"]) as (process, port):
        with contextlib.ExitStack() as stack:
            idle = [stack.enter_context(connect()) for _ in range(8)]
            for sock in idle:
                ping(sock)
            trigger = stack.enter_context(connect())
            for sock in [*idle, trigger]:
                if sock.recv(1):
                    raise RuntimeError("trailing data after cancellation")
            drained(process)
    print(f"verified {library}: admission, error reporting, pending read cancellation and drain", flush=True)


def process_stats(pid):
    # /proc/PID/stat reports process-wide CPU, including the reactor thread.
    fields = Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()
    status = Path(f"/proc/{pid}/status").read_text()
    return {
        "time_ns": time.monotonic_ns(),
        "cpu_seconds": (int(fields[11]) + int(fields[12])) / os.sysconf("SC_CLK_TCK"),
        "rss_kib": int(re.search(r"VmRSS:\s+(\d+)", status)[1]),
        "peak_rss_kib": int(re.search(r"VmHWM:\s+(\d+)", status)[1]),
        "threads": int(re.search(r"Threads:\s+(\d+)", status)[1]),
    }


def wait_until(timestamp):
    remaining = (timestamp - time.monotonic_ns()) / 1e9
    if remaining > 0:
        time.sleep(remaining)


def percentile(histogram, quantile):
    target = math.ceil(sum(histogram.values()) * quantile)
    total = 0
    for bucket, count in sorted(histogram.items()):
        total += count
        if total >= target:
            return bucket
    raise RuntimeError("empty latency histogram")


def trial(library, size, connections, args):
    clients = []
    framed = getattr(args, "framed", False)
    options = list(getattr(args, "server_arg", ()))
    if framed and library in ("zigexec", *PIPELINE_MODES):
        options.append("--length-prefixed")
    pipeline_metrics = library in PIPELINE_MODES
    paired = getattr(args, "libxev_pair", False)
    if paired:
        # Reserve the last accept until after /proc sampling and client drain.
        options.extend(("--sessions", str(connections + 1)))
    load_options = ["--framed"] if framed else []
    if getattr(args, "inflight", 1) != 1:
        load_options.extend(("--inflight", str(args.inflight)))
    if getattr(args, "read_delay_us", 0):
        load_options.extend(("--read-delay-us", str(args.read_delay_us)))
    if pipeline_metrics:
        options.extend(("--pipeline-metrics", "--sessions", str(connections + 1)))
    with server(library, args.server_cpu, options) as (process, port):
        # An idle session keeps /proc available while the last load clients exit.
        idle = socket.create_connection(("127.0.0.1", port), timeout=3) if pipeline_metrics else None
        try:
            workers = min(connections, len(args.client_cpus))
            for i in range(workers):
                count = connections // workers + (i < connections % workers)
                client = subprocess.Popen(
                    ["taskset", "-c", str(args.client_cpus[i]), str(CACHE / "echo-load"), str(port), str(count), str(size), *load_options],
                    stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                )
                clients.append(client)
            for client in clients:
                if ready_line(client) != "ready":
                    raise RuntimeError("unexpected client startup output")
            start = time.monotonic_ns() + 200_000_000
            measure_start = start + round(args.warmup * 1e9)
            end = measure_start + round(args.seconds * 1e9)
            for client in clients:
                client.stdin.write(f"{start} {measure_start} {end}\n")
                client.stdin.flush()
            wait_until(measure_start)
            before = process_stats(process.pid)
            wait_until(end)
            after = process_stats(process.pid)
            outputs = []
            for client in clients:
                out, err = client.communicate(timeout=15)
                if client.returncode:
                    raise RuntimeError(f"load generator failed: {err}")
                outputs.append(json.loads(out))
            if process.poll() is not None:
                raise RuntimeError("server exited during benchmark")
            metrics = {}
            if paired:
                with socket.create_connection(("127.0.0.1", port), timeout=5) as last:
                    last.shutdown(socket.SHUT_WR)
                    if last.recv(1):
                        raise RuntimeError("expected final EOF")
                drained(process)
            if idle is not None:
                idle.close()
                if process.wait(timeout=15) != 0:
                    raise RuntimeError("server failed to drain pipeline sessions")
                match = re.search(
                    r"pipeline_metrics allocations=(\d+) peak_live_bytes=(\d+) peak_queue_items=(\d+)",
                    process.stdout.read(),
                )
                if match is None:
                    raise RuntimeError("server did not report pipeline metrics")
                metrics = dict(zip(("allocations", "peak_live_bytes", "peak_queue_items"), map(int, match.groups())))
            histogram = Counter()
            for result in outputs:
                histogram.update(dict(result["histogram_us"]))
            completed = sum(r["completed"] for r in outputs)
            if completed == 0 or sum(histogram.values()) != completed:
                raise RuntimeError("invalid completion count")
            if pipeline_metrics:
                metrics["validated"] = sum(r["validated"] for r in outputs)
                metrics["allocations_per_echo"] = metrics["allocations"] / metrics["validated"]
            server_cpu = after["cpu_seconds"] - before["cpu_seconds"]
            sample_seconds = (after["time_ns"] - before["time_ns"]) / 1e9
            return {
                "library": library, "bytes": size, "connections": connections,
                "workers": workers, "completed": completed,
                "rps": completed / args.seconds,
                "payload_mib_s": completed * size / args.seconds / 1024**2,
                "mean_us": sum(r["latency_sum_ns"] for r in outputs) / completed / 1000,
                "p50_us": percentile(histogram, .50), "p95_us": percentile(histogram, .95), "p99_us": percentile(histogram, .99),
                "max_us": max(r["max_latency_ns"] for r in outputs) / 1000,
                "server_cpu_seconds": server_cpu,
                "server_cpu_percent": 100 * server_cpu / sample_seconds,
                "server_cpu_us_per_echo": server_cpu * 1e6 / completed,
                "server_sample_seconds": sample_seconds,
                "server_rss_kib": after["rss_kib"], "server_peak_rss_kib": after["peak_rss_kib"],
                "server_threads": after["threads"],
                "client_cpu_percent": 100 * sum(r["cpu_seconds"] for r in outputs) / args.seconds,
                "client_cpu_percent_per_worker": [100 * r["cpu_seconds"] / args.seconds for r in outputs],
                "client_results": outputs,
                **metrics,
            }
        finally:
            if idle is not None:
                idle.close()
            for client in clients:
                stop(client)


def report(data):
    groups = defaultdict(list)
    for row in data["trials"]:
        groups[(row["bytes"], row["connections"], row["library"])].append(row)
    config = data.get("config", {})
    inflight = config.get("inflight", 1)
    delay = config.get("read_delay_us", 0)
    lines = [
        "# TCP echo benchmark", "",
        "RPS counts complete validated echoes. MiB/s counts payload in one direction. "
        "Each column shows the median across trials, with latency percentiles computed per trial (1 µs buckets).",
    ]
    if config.get("libxev_pair"):
        lines.extend(["", "The matched pair is zigexec-flags0 and libxev. Both use io_uring flags = 0. "
                      "The zigexec row uses the default ring setup. All three check pending read cancellation, "
                      "reset and graceful drain separately from timed TCP traffic."])
    if inflight > 1:
        lines.extend(["", f"Each connection submits {inflight} requests per burst. "
                      "Latency runs from burst submission to each reply."])
    if delay:
        lines.extend(["", f"The client requests a {delay} µs pause after each reply."])
    lines.extend([
        "",
        "| Bytes | Connections | Library | Echoes/s | Min–max | MiB/s | p50 µs | p99 µs | Server CPU % | CPU µs/echo | RSS MiB |",
        "|---:|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|",
    ])
    for (size, connections, library), rows in sorted(groups.items()):
        def median(key):
            return statistics.median(r[key] for r in rows)
        lines.append(f"| {size} | {connections} | {library} | {median('rps'):,.0f} | {min(r['rps'] for r in rows):,.0f}–{max(r['rps'] for r in rows):,.0f} | {median('payload_mib_s'):.1f} | {median('p50_us'):.0f} | {median('p99_us'):.0f} | {median('server_cpu_percent'):.1f} | {median('server_cpu_us_per_echo'):.2f} | {median('server_rss_kib') / 1024:.1f} |")
    if any(library in PIPELINE_MODES for _, _, library in groups):
        lines.extend([
            "",
            "Allocator metrics cover startup, warmup, measured traffic and drain, including one idle session. "
            "Allocations/echo uses all validated replies, including warmup and drain. "
            "Peak live bytes counts storage held through the server allocator. "
            "Peak queued items is the high-water mark of a single session's queue.",
            "",
            "| Bytes | Connections | Mode | Allocations | Peak live bytes | Peak queued items | Allocations/echo |",
            "|---:|---:|---|---:|---:|---:|---:|",
        ])
        for (size, connections, library), rows in sorted(groups.items()):
            if library not in PIPELINE_MODES:
                continue
            metrics = [statistics.median(row[key] for row in rows) for key in ("allocations", "peak_live_bytes", "peak_queue_items")]
            ratio = statistics.median(row["allocations_per_echo"] for row in rows) if "allocations_per_echo" in rows[0] else None
            ratio_text = f"{ratio:.5f}" if ratio is not None else "n/a"
            lines.append(f"| {size} | {connections} | {library} | " + " | ".join(f"{metric:,.0f}" for metric in metrics) + f" | {ratio_text} |")
    return "\n".join(lines) + "\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--server-cpu", type=int, default=1)
    parser.add_argument("--client-cpus", default="2,3,4,5")
    parser.add_argument("--seconds", type=float, default=3)
    parser.add_argument("--warmup", type=float, default=1)
    parser.add_argument("--repetitions", type=int, default=5)
    parser.add_argument("--seed", type=int, default=20260919)
    parser.add_argument("--libraries", default=",".join(LIBRARIES))
    parser.add_argument("--scenarios", help="Comma-separated bytes:connections; default includes six cases")
    parser.add_argument("--server-arg", action="append", default=[], help="Pass an argument to each server, for example --server-arg=--tcp-nodelay")
    parser.add_argument("--framed", action="store_true", help="Send identical u32 big-endian length-prefixed traffic to each server")
    parser.add_argument("--libxev-pair", action="store_true", help="Compare identical ring flags and the default zigexec ring after lifecycle checks")
    parser.add_argument("--pipeline-compare", action="store_true", help="Compare serial, queued and pooled zigexec echo")
    parser.add_argument("--inflight", type=int, default=1, help="Requests per burst, per connection. Latency starts at batch submission")
    parser.add_argument("--read-delay-us", type=int, default=0, help="Pause between replies, one connection per client CPU")
    parser.add_argument("--verify-only", action="store_true")
    parser.add_argument("--output", type=Path, default=ROOT / "benchmarks/results/latest.json")
    args = parser.parse_args()
    args.client_cpus = [int(cpu) for cpu in args.client_cpus.split(",")]
    libraries = PIPELINE_MODES if args.pipeline_compare else args.libraries.split(",")
    scenarios = [tuple(map(int, item.split(":"))) for item in args.scenarios.split(",")] if args.scenarios else SCENARIOS
    if args.libxev_pair:
        if args.pipeline_compare or args.framed or args.server_arg or args.libraries != ",".join(LIBRARIES):
            parser.error("--libxev-pair supplies its own libraries and raw TCP options")
        if any(len(s) == 2 and s[1] > 256 for s in scenarios):
            parser.error("--libxev-pair limits admission to 256 simultaneous clients")
        libraries = LIBXEV_PAIR
        args.libraries = ",".join(libraries)
        args.server_arg = ["--tcp-nodelay", "--entries", "64"]
    if args.seconds <= 0 or args.warmup <= 0 or args.repetitions < 1:
        parser.error("duration, warmup and repetitions must be positive")
    if not args.client_cpus or len(set(args.client_cpus)) != len(args.client_cpus) or args.server_cpu in args.client_cpus:
        parser.error("server and client CPUs must be distinct")
    if not set([args.server_cpu, *args.client_cpus]) <= os.sched_getaffinity(0):
        parser.error("requested CPU is outside process affinity")
    if not libraries or not set(libraries) <= set([*LIBRARIES, *PIPELINE_MODES, *LIBXEV_PAIR, "baseline", "structured"]):
        parser.error("unknown library")
    if any(len(s) != 2 or not 8 <= s[0] <= 1048576 or not 1 <= s[1] <= 65536 for s in scenarios):
        parser.error("invalid bytes:connections")
    if not 1 <= args.inflight <= 65536 or not 0 <= args.read_delay_us < 1_000_000:
        parser.error("invalid burst depth or read delay")
    if args.read_delay_us and any(count > len(args.client_cpus) for _, count in scenarios):
        parser.error("delayed reads require at least one client CPU per connection")
    # Keep load on physical cores separate from the server, including SMT siblings.
    siblings = {cpu: Path(f"/sys/devices/system/cpu/cpu{cpu}/topology/thread_siblings_list").read_text().strip() for cpu in [args.server_cpu, *args.client_cpus]}
    if len(set(siblings.values())) != len(siblings):
        parser.error("select different physical cores; SMT siblings would compete")
    manifest = json.loads((CACHE / "build.json").read_text())
    if args.libxev_pair and not manifest.get("libxev_pair"):
        parser.error("rebuild with build.py --libxev-pair first")
    for binary, digest in manifest["binary_sha256"].items():
        if hashlib.sha256((CACHE / binary).read_bytes()).hexdigest() != digest:
            raise RuntimeError(f"binary changed since build: {binary}")
    for library in libraries:
        binary = server_binary(library)
        if f"{binary}-echo" not in manifest["binary_sha256"]:
            parser.error(f"{library} was not built; use build.py --baseline-ref for a baseline")
        if args.framed:
            options = [*args.server_arg, *(["--length-prefixed"] if library in ("zigexec", *PIPELINE_MODES) else [])]
            with server(library, args.server_cpu, options) as (_, port):
                with socket.create_connection(("127.0.0.1", port), timeout=3) as client:
                    message = bytes(range(256)) * 65
                    wire = struct.pack("!I", len(message)) + message + struct.pack("!I", 0)
                    client.sendall(wire)
                    client.shutdown(socket.SHUT_WR)
                    assert receive_exact(client, len(wire)) == wire and client.recv(1) == b""
        else:
            verify(library, args.server_cpu, args.server_arg if args.libxev_pair else ())
            if args.libxev_pair:
                verify_lifecycle(library, args.server_cpu, args.server_arg)
    if args.verify_only:
        return
    data = {
        "date_utc": datetime.datetime.now(datetime.timezone.utc).isoformat(),
        "environment": {
            "kernel": platform.platform(), "lscpu": subprocess.check_output(["lscpu"], text=True),
            "governor": Path(f"/sys/devices/system/cpu/cpu{args.server_cpu}/cpufreq/scaling_governor").read_text().strip() if Path(f"/sys/devices/system/cpu/cpu{args.server_cpu}/cpufreq/scaling_governor").exists() else "unknown",
            "cpu_siblings": siblings, "loadavg_at_start": list(os.getloadavg()),
        },
        "config": {**vars(args), "output": str(args.output), "scenarios": scenarios},
        "build": manifest, "trials": [],
        "harness_sha256": {p.name: hashlib.sha256(p.read_bytes()).hexdigest() for p in [Path(__file__), ROOT / "benchmarks/build.py"]},
    }
    args.output.parent.mkdir(parents=True, exist_ok=True)
    rng = random.Random(args.seed)
    # Interleave competitors within each scenario/round, never run servers in parallel.
    jobs = []
    rotations = {}
    if args.libxev_pair:
        # In six rounds each server is first/middle/last twice for every size.
        for case in scenarios:
            first = rng.sample(libraries, len(libraries))
            orders = [first[i:] + first[:i] for i in range(len(first))]
            rotations[case] = orders + [order[::-1] for order in orders]
    for repetition in range(args.repetitions):
        shuffled = list(scenarios)
        rng.shuffle(shuffled)
        for size, connections in shuffled:
            if args.libxev_pair:
                orders = rotations[size, connections]
                order = orders[repetition % len(orders)]
            else:
                order = list(libraries)
                rng.shuffle(order)
            jobs.extend((repetition, library, size, connections) for library in order)
    for index, (repetition, library, size, connections) in enumerate(jobs, 1):
        row = trial(library, size, connections, args)
        row["repetition"] = repetition
        data["trials"].append(row)
        temp = args.output.with_suffix(".tmp")
        temp.write_text(json.dumps(data, indent=2) + "\n")
        temp.replace(args.output)
        print(f"[{index}/{len(jobs)}] {library:7s} {size:5d} B c={connections:3d}: {row['rps']:10,.0f} echo/s p99={row['p99_us']} us cpu={row['server_cpu_percent']:.1f}% client={row['client_cpu_percent']:.1f}%", flush=True)
    args.output.with_suffix(".md").write_text(report(data))
    print(f"Saved {args.output} and {args.output.with_suffix('.md')}")


if __name__ == "__main__":
    main()
