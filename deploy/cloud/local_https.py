"""Run the cloud API on the local HTTPS test loopback only."""

import argparse
import ssl
from socketserver import ThreadingMixIn
from wsgiref.simple_server import WSGIServer, make_server
from wsgiref.simple_server import WSGIRequestHandler
from urllib.parse import urlsplit

from pace.cloud import create_app


class LocalServer(ThreadingMixIn, WSGIServer):
    daemon_threads = True
    allow_reuse_address = False


class LocalHandler(WSGIRequestHandler):
    def log_request(self, code="-", size="-"):
        self.log_message("%s %s %s", self.command, urlsplit(self.path).path, code)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--port", type=int, default=18775)
    parser.add_argument("--cert", required=True)
    parser.add_argument("--key", required=True)
    args = parser.parse_args()

    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.minimum_version = ssl.TLSVersion.TLSv1_2
    context.load_cert_chain(args.cert, args.key)
    with make_server("127.0.0.1", args.port, create_app(), server_class=LocalServer,
                     handler_class=LocalHandler) as server:
        server.socket = context.wrap_socket(server.socket, server_side=True)
        host, port = server.server_address
        print(f"PACE Cloud test server: https://{host}:{port}", flush=True)
        try:
            server.serve_forever()
        except KeyboardInterrupt:
            pass


if __name__ == "__main__":
    main()
