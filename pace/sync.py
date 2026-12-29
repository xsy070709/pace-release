"""Launch a private demo CalDAV account and PACE desktop, or join another host."""

import argparse
import getpass
import ipaddress
import os
from pathlib import Path
import secrets
import socket
import subprocess
import sys
import time
from contextlib import contextmanager

from pace.dav import SharedCalendar, Unavailable
from pace.store import ROOT


def password_for(directory):
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    users = directory / "users"
    if not users.exists():
        with os.fdopen(os.open(users, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w") as f:
            f.write("pace:" + secrets.token_hex(10) + "\n")
    return users.read_text(encoding="ascii").strip().split(":", 1)[1]


@contextmanager
def host(directory, port, lan=False):
    directory = Path(directory).resolve()
    password = password_for(directory)
    bind = "0.0.0.0" if lan else "127.0.0.1"
    with socket.socket() as probe:
        probe.bind((bind, port))
        port = probe.getsockname()[1]
    config = directory / "config"
    config.write_text(
        f"""[server]
hosts = {bind}:{port}
[auth]
type = htpasswd
htpasswd_filename = ./users
htpasswd_encryption = plain
[rights]
type = owner_only
[storage]
filesystem_folder = ./collections
[logging]
level = warning
""",
        encoding="utf-8",
    )
    executable, env = sys.executable, None
    if os.name == "nt" and sys.prefix != sys.base_prefix:
        # Own the server process directly. Terminating the venv launcher alone
        # can leave its child listening and holding the calendar folder open.
        executable = sys._base_executable
        env = dict(os.environ, __PYVENV_LAUNCHER__=sys.executable)
    proc = subprocess.Popen([executable, "-m", "radicale", "--config", "config"],
                            cwd=directory, env=env)
    try:
        calendar = SharedCalendar("127.0.0.1", port, password)
        for _ in range(80):
            if proc.poll() is not None:
                raise Unavailable("CalDAV 启动失败，请检查依赖和端口")
            try:
                with socket.create_connection(("127.0.0.1", port), timeout=0.3):
                    break
            except OSError:
                time.sleep(0.15)
        else:
            raise Unavailable("启动超时")
        calendar.provision()
        yield calendar, password
    finally:
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()


def addresses():
    try:
        ips = socket.gethostbyname_ex(socket.gethostname())[2]
    except OSError:
        return []
    return sorted(
        {
            a
            for a in ips
            if not ipaddress.ip_address(a).is_loopback and ipaddress.ip_address(a).is_private
        }
    )


def desktop(calendar, seed=False, pairing=None):
    from pace.syncdesk import SyncDesktop
    import tkinter as tk

    if seed:
        calendar.seed()
    calendar.get()
    root = tk.Tk()
    SyncDesktop(root, calendar, pairing)
    root.mainloop()


def main():
    parser = argparse.ArgumentParser(description="PACE 专用同步日历")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--lan", action="store_true", help="在受控局域网开放演示账户")
    mode.add_argument("--connect", metavar="IP", help="连接另一台电脑上的 PACE 内网 IPv4")
    parser.add_argument("--port", type=int, default=5232)
    parser.add_argument("--seed", action="store_true", help="仅首次为空日历填充 A 题")
    args = parser.parse_args()
    try:
        if not 1 <= args.port <= 65535:
            parser.error("端口无效")
        if args.connect:
            if args.seed:
                parser.error("请在主机上初始化样例")
            addr = ipaddress.IPv4Address(args.connect)
            if not addr.is_private or addr.is_multicast or addr.is_unspecified:
                parser.error("演示仅连接内网地址")
            calendar = SharedCalendar(str(addr), args.port, getpass.getpass("PACE password: "))
            desktop(calendar)
            return
        with host(ROOT / ".local" / "sync", args.port, args.lan) as (calendar, password):
            pairing = None
            if args.lan:
                urls = [f"http://{a}:{args.port}/" for a in addresses()]
                pairing = (urls or [f"http://<电脑内网 IPv4>:{args.port}/"], password)
            desktop(calendar, args.seed, pairing)
    except (OSError, ValueError) as exc:
        sys.exit(str(exc))


if __name__ == "__main__":
    main()
