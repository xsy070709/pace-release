"""HTTPS test fixture owned by one Flutter test process."""

import json
import os
from pathlib import Path
import ssl
import sys
import threading
from wsgiref.simple_server import make_server

from deploy.cloud.local_https import LocalHandler, LocalServer
from pace.cloud import account, create_app


def serve(server, users, pipe, run=None, stop=None):
    # A byte requests normal shutdown even with another write handle alive.
    # EOF also covers a crash before Dart can run its teardown callbacks.
    stopped = threading.Event()

    def watch_parent():
        try:
            os.read(pipe, 1)
        finally:
            stopped.set()

    threading.Thread(target=watch_parent, daemon=True).start()
    # Bound accept as well as the selector in handle_request. On Windows
    # another endpoint can disappear between readiness and accept.
    server.socket.settimeout(0.15)
    server.timeout = 0.15
    if run:
        with (run / "fixture.pid").open("x", encoding="ascii") as f:
            f.write(str(os.getpid()))
    print(json.dumps(users), flush=True)
    # A separate runner can revoke this file's lease even if an inherited
    # pipe handle stays open. Never signal an arbitrary PID or port owner.
    while (not stopped.is_set() and (not run or (run / "active").exists())
           and (not stop or not stop.exists())):
        server.handle_request()


def main():
    db, port, cert, key, *names = sys.argv[1:]
    run = os.environ.get("PACE_LOOPBACK_RUN")
    run = Path(run) if run else None
    app = create_app(db)
    users = {name: account(db, "create", name) for name in names}
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(cert, key)
    with make_server("127.0.0.1", int(port), app, LocalServer, LocalHandler) as server:
        # Complete TLS in the worker, so a stalled handshake cannot hold
        # the listener open after the tester disconnects.
        server.socket = context.wrap_socket(server.socket, server_side=True, do_handshake_on_connect=False)
        serve(server, users, sys.stdin.fileno(), run, Path(db).with_name("stop"))
    if run:
        (run / "closed").touch(exist_ok=False)


if __name__ == "__main__":
    main()
