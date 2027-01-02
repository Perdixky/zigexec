#!/usr/bin/env python3
"""Measure local reset recovery and cancellation to peer EOF separately from echo throughput."""
import argparse
import contextlib
import csv
import hashlib
import itertools
import json
import os
import random
import socket
import struct
import time
from pathlib import Path

from run import CACHE, LIBXEV_PAIR, drained, receive_exact, server

OPTIONS = ["--tcp-nodelay", "--entries", "64"]


def ping(sock):
    sock.sendall(b"test")
    if receive_exact(sock, 4) != b"test":
        raise RuntimeError("echo mismatch")


def reset(library, cpu):
    # A second connection is already in the backlog. With one permit, it can
    # receive a reply only after the failed session's resources are released.
    args = [*OPTIONS, "--sessions", "2", "--max-connections", "1"]
    with server(library, cpu, args) as (process, port):
        addr = ("127.0.0.1", port)
        with socket.create_connection(addr, 5) as first, socket.create_connection(addr, 5) as second:
            ping(first)
            first.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
            start = time.monotonic_ns()
            first.close()
            ping(second)
            elapsed = time.monotonic_ns() - start
            second.shutdown(socket.SHUT_WR)
            if second.recv(1):
                raise RuntimeError("expected EOF")
        drained(process, reset=True)
    return elapsed


def verify_backpressure(library, cpu):
    # Stop with a slow peer still connected and refusing to consume the echo.
    # Waiting for process exit before releasing the peer rules out an EOF rescue.
    args = [*OPTIONS, "--sessions", "2", "--cancel-on-last"]
    with server(library, cpu, args) as (process, port), socket.socket() as slow:
        addr = ("127.0.0.1", port)
        slow.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
        slow.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 16384)
        slow.settimeout(5)
        slow.connect(addr)
        ping(slow)
        slow.settimeout(.1)
        try:
            chunk = bytes(65536)
            for _ in range(256):
                slow.sendall(chunk)
        except TimeoutError:
            pass
        else:
            raise RuntimeError("failed to produce backpressure")
        with socket.create_connection(addr, 5):
            drained(process)


def cancel(library, cpu, count):
    # Do not close the idle clients to help a slow server finish. All their
    # reads must complete and the server must exit successfully on its own.
    limit = str(count + 1)
    args = [*OPTIONS, "--sessions", limit, "--max-connections", limit, "--cancel-on-last"]
    with server(library, cpu, args) as (process, port), contextlib.ExitStack() as stack:
        addr = ("127.0.0.1", port)
        peers = [stack.enter_context(socket.create_connection(addr, 5)) for _ in range(count)]
        for peer in peers:
            ping(peer)
        trigger = stack.enter_context(socket.socket())
        trigger.settimeout(5)
        start = time.monotonic_ns()
        trigger.connect(addr)
        for peer in peers:
            if peer.recv(1):
                raise RuntimeError("trailing data during cancellation")
        elapsed = time.monotonic_ns() - start
        if trigger.recv(1):
            raise RuntimeError("unexpected trigger response")
        drained(process)
    return elapsed


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--server-cpu", type=int, default=1)
    parser.add_argument("--client-cpu", type=int, default=2)
    parser.add_argument("--rounds", type=int, default=24)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    cpus = [args.server_cpu, args.client_cpu]
    if args.rounds < 1 or not set(cpus) <= os.sched_getaffinity(0):
        parser.error("select available CPUs and a positive number of rounds")
    if len({Path(f"/sys/devices/system/cpu/cpu{i}/topology/thread_siblings_list").read_text() for i in cpus}) != 2:
        parser.error("select separate physical cores")
    manifest = json.loads((CACHE / "build.json").read_text())
    if not manifest.get("libxev_pair"):
        parser.error("run build.py --libxev-pair first")
    for name, digest in manifest["binary_sha256"].items():
        if hashlib.sha256((CACHE / name).read_bytes()).hexdigest() != digest:
            raise RuntimeError(f"binary changed since build: {name}")
    os.sched_setaffinity(0, {args.client_cpu})
    for name in LIBXEV_PAIR:
        verify_backpressure(name, args.server_cpu)
        print(f"verified {name}: cancellation under backpressure", flush=True)
    orders = list(itertools.permutations(LIBXEV_PAIR))
    rng = random.Random(20270101)
    args.output.parent.mkdir(parents=True, exist_ok=True)
    with args.output.open("w", newline="") as report:
        rows = csv.writer(report)
        rows.writerow(["round", "scenario", "peers", "library", "elapsed_ns"])
        for i in range(args.rounds):
            if i % len(orders) == 0:
                rng.shuffle(orders)
            for count in rng.sample([0, 32, 256], 3):
                for name in orders[i % len(orders)]:
                    elapsed = cancel(name, args.server_cpu, count) if count else reset(name, args.server_cpu)
                    rows.writerow([i + 1, "cancel" if count else "reset", count or 1, name, elapsed])
            report.flush()
            print(f"completed round {i + 1}/{args.rounds}", flush=True)


if __name__ == "__main__":
    main()
