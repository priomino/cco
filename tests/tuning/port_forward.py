#!/usr/bin/env python3
"""Minimal TCP port forwarder: 0.0.0.0:LISTEN -> 127.0.0.1:TARGET.
Run as a sidecar with --network container:cco-engine-cpu -p LISTEN:LISTEN."""
import socket
import sys
import threading

LISTEN = int(sys.argv[1]) if len(sys.argv) > 1 else 8889
TARGET = int(sys.argv[2]) if len(sys.argv) > 2 else 8889


def pipe(src, dst):
    try:
        while True:
            data = src.recv(65536)
            if not data:
                break
            dst.sendall(data)
    except OSError:
        pass
    finally:
        try:
            src.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass
        src.close()
        dst.close()


srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("0.0.0.0", LISTEN))
srv.listen(64)
print(f"forwarding 0.0.0.0:{LISTEN} -> 127.0.0.1:{TARGET}", flush=True)
while True:
    client, _ = srv.accept()
    upstream = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    upstream.connect(("127.0.0.1", TARGET))
    threading.Thread(target=pipe, args=(client, upstream), daemon=True).start()
    threading.Thread(target=pipe, args=(upstream, client), daemon=True).start()
