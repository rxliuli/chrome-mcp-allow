#!/usr/bin/env python3
"""Launches the MCP trigger in a fresh session so cleanup can kill it by process group.

Usage:
  spawn-trigger.py session <trigger.mjs> <result.json> <pidfile> <logfile> <timeoutMs>
  spawn-trigger.py detach  <trigger.mjs> <result.json> <pidfile> <logfile> <timeoutMs>

session: keeps the caller as parent (the trigger inherits this shell's ancestry chain) but
         creates a new session/process group whose id equals the trigger PID.
detach:  double-forks with setsid so the trigger's parent becomes launchd (PID 1) and its
         process group id equals the trigger PID. The launcher returns immediately.
"""
import os
import sys


def main() -> None:
    if len(sys.argv) != 7 or sys.argv[1] not in ("session", "detach"):
        print(
            "usage: spawn-trigger.py <session|detach> <trigger.mjs> <result.json> <pidfile> <logfile> <timeoutMs>",
            file=sys.stderr,
        )
        sys.exit(2)

    mode, trigger, result, pidfile, logfile, timeout_ms = sys.argv[1:7]
    node = os.environ.get("NODE_BIN", "node")

    if mode == "detach":
        first = os.fork()
        if first > 0:
            os.waitpid(first, 0)
            sys.exit(0)
        os.setsid()
        second = os.fork()
        if second > 0:
            os._exit(0)
        # Grandchild: parent is (or becomes) launchd, new session leader.
        os.setsid()
    else:
        os.setsid()

    with open(pidfile, "w") as handle:
        handle.write(f"{os.getpid()} {os.getpgrp()}\n")

    devnull = os.open(os.devnull, os.O_RDONLY)
    os.dup2(devnull, 0)
    os.close(devnull)
    log_fd = os.open(logfile, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o644)
    os.dup2(log_fd, 1)
    os.dup2(log_fd, 2)
    os.close(log_fd)

    os.execvp(node, [node, trigger, result, str(timeout_ms)])


if __name__ == "__main__":
    main()
