"""CalDAV controls for the existing PACE desktop."""

from datetime import datetime, timedelta
import tkinter as tk
from tkinter import messagebox

from pace.dav import new_event
from pace.desk import Desktop, btn, label, panel, SOFT, TEAL, INK, font
from pace.engine import describe
from pace.extract import TZ, as_dt


class SyncDesktop(Desktop):
    def __init__(self, root, calendar, pairing=None):
        self.pairing = pairing
        self.offline = False
        super().__init__(root, calendar)
        root.title("PACE 步调  /  共享日历")
        root.bind("<F5>", lambda _: self.refresh())

    def toolbar(self, bar):
        self.selector.configure(width=16, state="disabled")
        if self.pairing:
            btn(bar, "连接设备", self.connect_info).pack(side="right")
        btn(bar, "刷新", self.refresh).pack(side="right", padx=6)
        btn(bar, "新建", self.editor, True).pack(side="right")
        self.tip.configure(text="CalDAV  /  北京时间")

    def connect_info(self):
        urls, password = self.pairing
        messagebox.showinfo(
            "添加 CalDAV 账户",
            "选择与手机同一网络的地址\n"
            + "\n".join(urls)
            + f"\n\n账户    pace\n密码    {password}\n日历    PACE\n\n"
            "仅供受控内网和虚构日程。请勿投屏或分享口令。",
            parent=self.root,
        )

    def restore(self):
        super().restore()
        if (
            not any(e["uid"].endswith("@study.example.invalid") for e in self.state["events"])
            or self.state["skipped"]
        ):
            self.text.delete("1.0", "end")
            self.invalidate("新建日程，或在手机日历中选择 PACE 后添加活动。")
        self.connected()

    def connected(self):
        self.offline = False
        skipped = self.state["skipped"]
        if skipped:
            self.status(f"{skipped} 条特殊日程仅在系统日历显示", True)
        else:
            self.status("已读回  " + datetime.now(TZ).strftime("%H:%M:%S"))

    def show_calendar(self, state):
        self.state = state
        count = len(state["events"])
        self.cal_label.configure(text=f"PACE  ·  {count} 条    点击日程编辑")
        self.cal.configure(state="normal")
        self.cal.delete("1.0", "end")
        if not count:
            self.cal.insert("end", "还没有日程。点击右上角“新建”。")
        for index, event in enumerate(state["events"]):
            tag = "entry_" + str(index)
            self.cal.insert("end", describe(event) + "   ", (tag, "t"))
            prefix = ("☑ " if event.get("completed") else "☐ ") if event.get("type") == "task" else ""
            self.cal.insert("end", prefix + event["title"] + "\n", tag)
            self.cal.tag_bind(tag, "<Button-1>", lambda _, item=event: self.editor(item))
            self.cal.tag_bind(tag, "<Enter>", lambda _: self.cal.configure(cursor="hand2"))
            self.cal.tag_bind(tag, "<Leave>", lambda _: self.cal.configure(cursor="arrow"))
        self.cal.configure(state="disabled")

    def refresh(self):
        try:
            fresh = self.store.get()
        except (OSError, ValueError):
            self.offline = True
            self.invalidate("连接中断，保留上次读取的日程。恢复后请重新核对。")
            self.status("离线 · 暂停写入", True)
            return
        if self.state["revision"] != fresh["revision"]:
            self.show_calendar(fresh)
            self.invalidate("共享日历已更新，请重新核对。")
        self.connected()

    def poll(self):
        self.refresh()
        self.tick = self.root.after(2000, self.poll)

    def editor(self, event=None):
        if self.offline:
            self.refresh()
            if self.offline:
                return
            # An event selected before recovery may already be obsolete.
            if event and event not in self.state["events"]:
                return
        if event and event["all_day"]:
            messagebox.showinfo("全天日程", "请在系统日历中修改这条全天日程。", parent=self.root)
            return
        revision = self.state["revision"]
        if event and any(as_dt(event[k]).second for k in ("start", "end")):
            messagebox.showinfo(
                "精确到秒的日程", "请在系统日历中编辑，避免时间精度损失。", parent=self.root
            )
            return
        start = (
            as_dt(event["start"])
            if event
            else datetime.now(TZ).replace(second=0, microsecond=0) + timedelta(minutes=30)
        )
        end = as_dt(event["end"]) if event else start + timedelta(hours=1)
        win = tk.Toplevel(self.root)
        win.title("编辑日程" if event else "新建日程")
        win.transient(self.root)
        win.resizable(False, False)
        box = panel(win, padx=22, pady=18)
        box.pack()
        fields = []
        fmt = "%Y-%m-%d %H:%M"
        for name, value in (
            ("标题", event["title"] if event else ""),
            ("开始时间 · 北京时间", start.strftime(fmt)),
            ("结束时间 · 截止事项可与开始相同", end.strftime(fmt)),
        ):
            label(box, name, 14, TEAL, True).pack(anchor="w", pady=(8, 4))
            entry = tk.Entry(box, font=font(16), width=33, bg=SOFT, fg=INK, relief="flat")
            entry.insert(0, value)
            entry.pack(ipady=6)
            fields.append(entry)
        kind = tk.StringVar(value=event.get("type", "event") if event else "event")
        completed = tk.BooleanVar(value=event.get("completed", False) if event else False)
        reminder = tk.StringVar(value=("默认" if not event or "reminder_minutes" not in event else "关闭" if event["reminder_minutes"] is None else "提前分钟"))
        minutes = tk.StringVar(value=str(event.get("reminder_minutes") if event and event.get("reminder_minutes") is not None else 15))
        choices = panel(box)
        choices.pack(fill="x", pady=(10, 0))
        tk.Radiobutton(choices, text="日程", variable=kind, value="event", state="disabled" if event else "normal").pack(side="left")
        tk.Radiobutton(choices, text="任务（开始时间为截止时间）", variable=kind, value="task", state="disabled" if event else "normal").pack(side="left")
        done = tk.Checkbutton(box, text="任务已完成", variable=completed)
        done.pack(anchor="w")
        alert = panel(box)
        alert.pack(fill="x")
        label(alert, "提醒", 14, TEAL, True).pack(side="left")
        tk.OptionMenu(alert, reminder, "默认", "关闭", "提前分钟").pack(side="left")
        delay_entry = tk.Entry(alert, textvariable=minutes, width=6)
        delay_entry.pack(side="left")

        def update_controls(*_):
            task = kind.get() == "task"
            done.configure(state="normal" if task else "disabled")
            fields[2].configure(state="disabled" if task else "normal")
            delay_entry.configure(state="normal" if reminder.get() == "提前分钟" else "disabled")

        kind.trace_add("write", update_controls)
        reminder.trace_add("write", update_controls)
        update_controls()
        actions = panel(box)
        actions.pack(fill="x", pady=(18, 0))

        def submit(remove=False):
            if remove and not messagebox.askyesno(
                "删除共享日程", "确定从所有连接到 PACE 的设备删除这条日程？", parent=win
            ):
                return
            if remove:
                change, action = event, "delete"
            else:
                try:
                    times = [
                        datetime.strptime(f.get().strip(), fmt).replace(tzinfo=TZ)
                        for f in fields[1:2 if kind.get() == "task" else 3]
                    ]
                    if kind.get() == "task":
                        times.append(times[0])
                except ValueError:
                    messagebox.showerror(
                        "时间格式", "请使用年-月-日 时:分，例如 2026-12-23 19:00", parent=win
                    )
                    return
                change = new_event(fields[0].get(), *times)
                if kind.get() == "task":
                    change.update(type="task", completed=completed.get())
                if reminder.get() == "关闭":
                    change["reminder_minutes"] = None
                elif reminder.get() == "提前分钟":
                    try:
                        delay = int(minutes.get())
                        if not 0 <= delay <= 40320:
                            raise ValueError
                    except ValueError:
                        messagebox.showerror("提醒时间", "请输入 0 到 40320 之间的整数分钟。", parent=win)
                        return
                    change["reminder_minutes"] = delay
                action = "add"
                if event:
                    change["uid"] = event["uid"]
                    action = "move"
            try:
                state = self.store.change(revision, change, action)
            except (OSError, ValueError) as exc:
                messagebox.showwarning(
                    "保存未确认",
                    str(exc) + "\n如连接中断，请关闭编辑框，刷新核对后再操作。",
                    parent=win,
                )
                return
            self.show_calendar(state)
            self.invalidate("日历已修改，请重新核对通知。")
            self.connected()
            win.destroy()

        if event:
            btn(actions, "删除", lambda: submit(True)).pack(side="left")
        btn(actions, "保存", submit, True).pack(side="right")
        btn(actions, "取消", win.destroy).pack(side="right", padx=6)
        fields[0].focus_set()
        win.grab_set()
