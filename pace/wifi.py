"""PACE phone gateway for a trusted local network."""
import argparse
import ipaddress
import secrets
import threading
from pathlib import Path

from pace.mobile import make_server


def pairing_token(folder):
    folder.mkdir(parents=True, exist_ok=True)
    path = folder / "token"
    if not path.exists():
        path.write_text(secrets.token_urlsafe(32), encoding="ascii")
    return path.read_text(encoding="ascii").strip()


def serve(bind, port, folder, headless, assistant=False):
    address = ipaddress.IPv4Address(bind)
    allowed = ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "127.0.0.0/8")
    if not any(address in ipaddress.IPv4Network(network) for network in allowed):
        raise ValueError("请选择电脑的私有网络 IPv4 地址")
    from pace.sync import host

    folder = Path(folder).resolve()
    token = pairing_token(folder)
    stop_file = folder / "stop"
    if stop_file.exists():
        stop_file.unlink()
    with host(folder, 5232) as (calendar, _):
        memory = None
        if assistant:
            from pace.memory_store import MemoryStore
            memory = MemoryStore(folder / "assistant.sqlite3")
        server = make_server(calendar, str(address), port, token, assistant=assistant, memory=memory)
        server.timeout = 0.5
        stopped = threading.Event()

        def run():
            while not stopped.is_set() and not stop_file.exists():
                server.handle_request()
            stopped.set()

        thread = threading.Thread(target=run, daemon=True)
        thread.start()
        try:
            print("无线同步服务已启动", flush=True)
            if headless:
                stopped.wait()
            else:
                import tkinter as tk
                from tkinter import messagebox
                from pace.syncdesk import SyncDesktop

                class WifiDesktop(SyncDesktop):
                    def connect_info(self):
                        messagebox.showinfo("手机配对", f"地址  http://{address}:{port}\n配对码  {token}",
                                            parent=self.root)

                root = tk.Tk()
                WifiDesktop(root, calendar, ([f"http://{address}:{port}"], token))

                def check_stop():
                    if stopped.is_set():
                        root.destroy()
                    else:
                        root.after(500, check_stop)

                root.after(500, check_stop)
                root.mainloop()
        finally:
            stopped.set()
            thread.join()
            server.server_close()
            if stop_file.exists():
                stop_file.unlink()


def main():
    parser = argparse.ArgumentParser(description="启动手机无线同步")
    parser.add_argument("--bind", required=True)
    parser.add_argument("--port", type=int, default=18765)
    parser.add_argument("--folder", default=".local/wifi-lab")
    parser.add_argument("--headless", action="store_true")
    parser.add_argument("--assistant", action="store_true", help="允许本机客户端请求 Paratera 预览，可能产生费用")
    args = parser.parse_args()
    if not 1 <= args.port <= 65535:
        parser.error("端口无效")
    if args.assistant and args.bind != "127.0.0.1":
        parser.error("助手仅支持 --bind 127.0.0.1")
    serve(args.bind, args.port, args.folder, args.headless, args.assistant)


if __name__ == "__main__":
    main()
