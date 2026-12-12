#!/usr/bin/env python3
# mcp_bridge.py - TCP proxy bridging Claude Code (on cco_net, internal) to the
# host agent (on the Windows host, reachable via a second bridge network).
#
# Listens on :8765 inside this container. Connections from cco_net containers
# are proxied to host.docker.internal:8765 where the host agent runs.
#
# Usage: python mcp_bridge.py [--listen :8765] [--upstream host.docker.internal:8765]
import argparse
import socket
import sys
import threading


def pipe(src, dst, shutdown_evt):
    try:
        while not shutdown_evt.is_set():
            data = src.recv(65536)
            if not data:
                break
            dst.sendall(data)
    except OSError:
        pass
    finally:
        shutdown_evt.set()
        try:
            src.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass
        try:
            dst.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass


def handle(client, upstream_addr, shutdown_evt):
    try:
        upstream = socket.create_connection(upstream_addr, timeout=30)
    except OSError as e:
        sys.stderr.write(f"bridge: cannot connect to upstream {upstream_addr}: {e}\n")
        client.close()
        return

    t1 = threading.Thread(target=pipe, args=(client, upstream, shutdown_evt), daemon=True)
    t2 = threading.Thread(target=pipe, args=(upstream, client, shutdown_evt), daemon=True)
    t1.start()
    t2.start()
    t1.join()
    t2.join()
    try:
        client.close()
    except OSError:
        pass
    try:
        upstream.close()
    except OSError:
        pass


def main():
    ap = argparse.ArgumentParser(description="CCO MCP bridge proxy")
    ap.add_argument("--listen", default=":8765", help="listen address (host:port or :port)")
    ap.add_argument("--upstream", default="host.docker.internal:8765", help="upstream host:port")
    args = ap.parse_args()

    if args.listen.startswith(":"):
        listen_host, listen_port = "0.0.0.0", int(args.listen[1:])
    else:
        listen_host, listen_port = args.listen.rsplit(":", 1)
        listen_port = int(listen_port)

    if ":" in args.upstream:
        upstream_host, upstream_port = args.upstream.rsplit(":", 1)
        upstream_port = int(upstream_port)
    else:
        upstream_host, upstream_port = args.upstream, 8765
    upstream_addr = (upstream_host, upstream_port)

    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind((listen_host, listen_port))
    srv.listen(128)
    print(f"mcp-bridge listening on {listen_host}:{listen_port} -> {upstream_addr}", flush=True)

    try:
        while True:
            client, _ = srv.accept()
            threading.Thread(target=handle, args=(client, upstream_addr, threading.Event()), daemon=True).start()
    except KeyboardInterrupt:
        pass
    finally:
        srv.close()


if __name__ == "__main__":
    main()
