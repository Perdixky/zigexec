#!/usr/bin/env python3
"""Profile validated echo traffic with perf, gating events to the steady-state window.
Paired runs use unprivileged per-process perf. The full tracepoint set needs
noninteractive sudo. Neither mode changes sysctls.
"""
import argparse
import csv
import hashlib
import json
import os
import random
import select
import signal
import socket
import subprocess
import time
from pathlib import Path

import run as bench

EVENTS = ["cycles:u", "cycles:k", "instructions:u", "instructions:k", "branch-misses:u", "cache-misses:u", "task-clock", "context-switches", "cpu-migrations", "syscalls:sys_enter_io_uring_enter", "syscalls:sys_enter_futex", "syscalls:sys_enter_read", "syscalls:sys_enter_write"]


PAIR_EVENTS = ["cycles:u", "cycles:k", "instructions:u", "instructions:k",
               "branch-misses:u", "cache-misses:u", "task-clock", "context-switches"]
PAIR_OPTIONS = ["--tcp-nodelay", "--entries", "64"]


def cpu_ticks(pid, cpu):
    # Read both views. The pinned CPU includes interrupts and unrelated work.
    fields = Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()
    row = next(line for line in Path("/proc/stat").read_text().splitlines()
               if line.startswith(f"cpu{cpu} "))
    return dict(zip(("user", "kernel", "core_user", "core_nice", "core_system",
                     "core_idle", "core_iowait", "core_irq", "core_softirq"),
                    map(int, fields[11:13] + row.split()[1:8]), strict=True))


def capture(library, connections, mode, repetition, args):
    directory = args.output / f"{library}-c{connections}-{mode}-{repetition}"
    directory.mkdir(parents=True, exist_ok=False)
    control = directory / "control.fifo"
    ack = directory / "ack.fifo"
    os.mkfifo(control)
    os.mkfifo(ack)
    control_fd = os.open(control, os.O_RDWR | os.O_NONBLOCK)
    ack_fd = os.open(ack, os.O_RDWR | os.O_NONBLOCK)
    clients = []
    profiler = None
    log = (directory / "perf.log").open("w")

    paired = args.libxev_pair

    def interrupt():
        if paired:
            profiler.send_signal(signal.SIGINT)
        else:
            subprocess.run(["sudo", "-n", "kill", "-INT", str(profiler.pid)], check=True)
        profiler.wait(timeout=30)

    def command(value):
        start = time.monotonic_ns()
        os.write(control_fd, (value + "\n").encode())
        if not select.select([ack_fd], [], [], 10)[0]:
            raise RuntimeError(f"perf {value} timed out: {(directory / 'perf.log').read_text()}")
        reply = os.read(ack_fd, 4096)
        if reply.strip(b"\x00\n ") != b"ack":
            raise RuntimeError(f"unexpected perf control acknowledgment: {reply!r}")
        return {"sent_ns": start, "ack_ns": time.monotonic_ns()}

    try:
        options = [*PAIR_OPTIONS, "--sessions", str(connections + 1)] if paired else []
        with bench.server(library, args.server_cpu, options) as (server, port):
            workers = min(connections, len(args.client_cpus))
            for i in range(workers):
                client = subprocess.Popen(["taskset", "-c", str(args.client_cpus[i]), str(bench.CACHE / "echo-load"), str(port), str(connections // workers + (i < connections % workers)), str(args.bytes)], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
                clients.append(client)
            for client in clients:
                if bench.ready_line(client) != "ready":
                    raise RuntimeError("load generator not ready")
            tids = sorted(int(p.name) for p in Path(f"/proc/{server.pid}/task").iterdir())
            events = PAIR_EVENTS if paired else EVENTS
            if mode == "record":
                events = [args.record_event]
            prefix = [] if paired else ["sudo", "-n"]
            cmd = [*prefix, "perf", mode, "-p", str(server.pid), "-D", "-1",
                   "--control", f"fifo:{control},{ack}", "-e", ",".join(events)]
            if mode == "stat":
                cmd += ["-x", ";", "-o", str(directory / "stat.csv")]
            else:
                cmd += ["-F", "3999" if paired else "499", "-o", str(directory / "perf.data"), "--timestamp", "--sample-cpu"]
                if not paired:
                    cmd += ["--call-graph", "dwarf,8192"]
            profiler = subprocess.Popen(cmd, stdout=log, stderr=log)
            command("disable") # Also confirms that all server threads are attached.
            start = time.monotonic_ns() + 200_000_000
            measure = start + round(args.warmup * 1e9)
            end = measure + round(args.seconds * 1e9)
            for client in clients:
                client.stdin.write(f"{start} {measure} {end}\n")
                client.stdin.flush()
            bench.wait_until(measure)
            before = cpu_ticks(server.pid, args.server_cpu) if paired else bench.process_stats(server.pid)
            enable = command("enable")
            bench.wait_until(end)
            disable = command("disable")
            after = cpu_ticks(server.pid, args.server_cpu) if paired else bench.process_stats(server.pid)
            interrupt()
            if profiler.returncode not in (0, -signal.SIGINT):
                raise RuntimeError(f"perf failed, see {directory / 'perf.log'}")
            if paired and mode == "stat":
                with (directory / "stat.csv").open(newline="") as source:
                    measured = {row[2] for row in csv.reader(source, delimiter=";")
                                if len(row) >= 5 and not row[0].startswith(("#", "<"))
                                and row[4].strip() and float(row[4]) > 0}
                if missing := set(events) - measured:
                    raise RuntimeError(f"missing perf counters {sorted(missing)}, see {directory / 'stat.csv'}")
            outputs = []
            for client in clients:
                out, err = client.communicate(timeout=15)
                if client.returncode:
                    raise RuntimeError(err)
                result = json.loads(out)
                assert sum(n for _, n in result["histogram_us"]) == result["completed"]
                outputs.append(result)
            completed = sum(r["completed"] for r in outputs)
            if not completed or server.poll() is not None:
                raise RuntimeError("invalid run")
            if paired:
                ns_per_tick = 1e9 / os.sysconf("SC_CLK_TCK")
                times = {f"{key}_ns_per_echo": (after[key] - value) * ns_per_tick / completed
                         for key, value in before.items()}
                cpu_us = (times["user_ns_per_echo"] + times["kernel_ns_per_echo"]) / 1000
            else:
                times = {}
                cpu_us = (after["cpu_seconds"] - before["cpu_seconds"]) * 1e6 / completed
            metadata = {"library": library, "connections": connections, "bytes": args.bytes, "mode": mode, "repetition": repetition, "server_pid": server.pid, "server_tids": tids, "perf_command": cmd, "perf_exit_code": profiler.returncode, "measure_start_ns": measure, "measure_end_ns": end, "enable": enable, "disable": disable, "completed": completed, "rps": completed / args.seconds, "cpu_us_per_echo": cpu_us, "client_results": outputs, **times}
            if paired:
                with socket.create_connection(("127.0.0.1", port), timeout=5) as last:
                    last.shutdown(socket.SHUT_WR)
                    if last.recv(1):
                        raise RuntimeError("expected final EOF")
                bench.drained(server)
            (directory / "metadata.json").write_text(json.dumps(metadata, indent=2) + "\n")
            print(f"{library} c={connections} {mode} #{repetition}: {completed / args.seconds:,.0f} echo/s; enable delay {(enable['ack_ns'] - measure)/1e6:.2f} ms", flush=True)
            return metadata
    finally:
        if profiler is not None and profiler.poll() is None:
            interrupt()
        for client in clients:
            bench.stop(client)
        log.close()
        os.close(control_fd)
        os.close(ack_fd)
        control.unlink()
        ack.unlink()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--libxev-pair", action="store_true", help="Profile the two matched flags=0 echo servers without sudo")
    parser.add_argument("--libraries", default="zigexec,libxev,zio")
    parser.add_argument("--connections", default="32,256")
    parser.add_argument("--bytes", type=int, default=64)
    parser.add_argument("--seconds", type=float, default=10)
    parser.add_argument("--warmup", type=float, default=2)
    parser.add_argument("--repetitions", type=int, default=3)
    parser.add_argument("--mode", choices=["stat", "record"], default="stat")
    parser.add_argument("--record-event", default="cycles", help="cycles for whole-process profile; cycles:u for detailed userspace sampling")
    parser.add_argument("--server-cpu", type=int, default=1)
    parser.add_argument("--client-cpus", default="2,3,4,5")
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    args.output = args.output.resolve()
    args.client_cpus = list(map(int, args.client_cpus.split(",")))
    if args.libxev_pair:
        args.libraries = "zigexec-flags0,libxev"
    libraries = args.libraries.split(",")
    connections = list(map(int, args.connections.split(",")))
    if args.seconds <= 0 or args.warmup <= 0 or args.repetitions < 1 or any(c < 1 for c in connections) or not 8 <= args.bytes <= 1048576:
        parser.error("invalid workload")
    cpus = [args.server_cpu, *args.client_cpus]
    if not args.client_cpus or len(cpus) != len(set(cpus)) or not set(cpus) <= os.sched_getaffinity(0):
        parser.error("CPUs must be distinct and allowed")
    siblings = [Path(f"/sys/devices/system/cpu/cpu{c}/topology/thread_siblings_list").read_text().strip() for c in cpus]
    if len(siblings) != len(set(siblings)):
        parser.error("select distinct physical cores")
    manifest = json.loads((bench.CACHE / "build.json").read_text())
    if args.libxev_pair and (not manifest.get("libxev_pair") or max(connections) > 256):
        parser.error("use build.py --libxev-pair and at most 256 clients")
    for lib in [*libraries, "echo-load"]:
        name = "echo-load" if lib == "echo-load" else f"{bench.server_binary(lib)}-echo"
        if hashlib.sha256((bench.CACHE / name).read_bytes()).hexdigest() != manifest["binary_sha256"][name]:
            raise RuntimeError(f"binary differs from manifest: {name}")
    args.output.mkdir(parents=True, exist_ok=True)
    (args.output / "profile.py").write_bytes(Path(__file__).read_bytes())
    info = {"config": {**vars(args), "output": str(args.output)}, "build": manifest, "perf_version": subprocess.check_output(["perf", "--version"], text=True).strip(), "kernel": os.uname().release, "perf_event_paranoid": Path('/proc/sys/kernel/perf_event_paranoid').read_text().strip(), "script_sha256": hashlib.sha256(Path(__file__).read_bytes()).hexdigest()}
    (args.output / "manifest.json").write_text(json.dumps(info, indent=2) + "\n")
    for lib in libraries:
        bench.verify(lib, args.server_cpu, PAIR_OPTIONS if args.libxev_pair else ())
        if args.libxev_pair:
            bench.verify_lifecycle(lib, args.server_cpu, PAIR_OPTIONS)
    rng = random.Random(20260920)
    for repetition in range(args.repetitions):
        for count in connections:
            order = list(libraries)
            if args.libxev_pair:
                if repetition % 2:
                    order.reverse()
            else:
                rng.shuffle(order)
            for lib in order:
                capture(lib, count, args.mode, repetition, args)


if __name__ == "__main__":
    main()
