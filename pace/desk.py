"""桌面验证器。所有写入都经过 Store，主窗口定时读回已经确认的状态。"""

from __future__ import annotations
import sqlite3
import tkinter as tk
from tkinter import ttk, messagebox
from pace.engine import EDIT, LABEL, describe, conflicts, project, conflict_text

INK = "#142f40"
BODY = "#324b5b"
DIM = "#506a78"
TEAL = "#006859"
ORANGE = "#a4411e"
PAPER = "#ffffff"
SOFT = "#eff4f5"
OK = "#e3f3ed"
ALERT = "#fcece3"
FONT = "Microsoft YaHei UI"


def font(n, bold=False):
    return (FONT, -n, "bold" if bold else "normal")


def label(parent, s, sz=15, fg=BODY, b=False, **kw):
    bg = kw.pop("bg", parent["bg"])
    return tk.Label(
        parent, text=s, font=font(sz, b), bg=bg, fg=fg, anchor="w", justify="left", bd=0, **kw
    )


def btn(parent, s, fn, primary=False):
    return tk.Button(
        parent,
        text=s,
        command=fn,
        relief="flat",
        bd=0,
        padx=14,
        pady=8,
        font=font(14, True),
        cursor="hand2",
        fg=PAPER if primary else TEAL,
        bg=TEAL if primary else OK,
        activebackground="#cbe8e1",
        activeforeground=INK,
        disabledforeground="#93a9a8",
    )


def panel(parent, bg=PAPER, **kw):
    return tk.Frame(parent, bg=bg, **kw)


def clear(parent):
    for child in parent.winfo_children():
        child.destroy()


class Desktop:
    def __init__(self, root, store, server=None):
        self.root, self.store = root, store
        self.case = None
        self.state = None
        self.p = None
        self.checks = {}
        self.input_at_preview = None
        root.title("PACE 步调  /  日程核对")
        root.configure(bg=SOFT)
        root.geometry(
            f"{min(root.winfo_screenwidth()-48,1160)}x{min(root.winfo_screenheight()-90,790)}"
        )
        root.minsize(940, 625)
        bar = panel(root, INK, padx=22, pady=13)
        bar.pack(fill="x")
        label(bar, "PACE", 24, PAPER, True).pack(side="left")
        label(bar, "步调    /    日程核对", 16, "#d8ebe9", True).pack(side="left", padx=14)
        tip = (
            f"联调端口 {server.server_port}     配对码 {server.pin}"
            if server
            else "本地测试日历     北京时间"
        )
        self.tip = label(bar, tip, 14, "#c7dfdf")
        self.tip.pack(side="right")
        choose = panel(root, SOFT, padx=22, pady=13)
        choose.pack(fill="x")
        opts = [c + "   " + s["name"] for c, s in store.samples.items()]
        self.selector = ttk.Combobox(choose, values=opts, font=font(15), width=17, state="readonly")
        self.selector.pack(side="left", ipady=3)
        self.selector.current(0)
        self.selector.bind("<<ComboboxSelected>>", lambda _: self.switch(self.selector.get()[0]))
        label(choose, "我的组别", 14, DIM).pack(side="left", padx=(20, 9))
        self.role = tk.StringVar()
        tk.Entry(
            choose, textvariable=self.role, font=font(15), width=10, relief="solid", bd=1, fg=INK
        ).pack(side="left", ipady=5)
        self.toolbar(choose)
        self.banner = label(choose, "", 13, TEAL, True, wraplength=310)
        self.banner.pack(side="right", padx=8)
        body = panel(root, SOFT)
        body.pack(fill="both", expand=True, padx=20, pady=(0, 18))
        body.grid_rowconfigure(0, weight=1)
        body.grid_columnconfigure(0, weight=43, uniform="g")
        body.grid_columnconfigure(1, weight=57, uniform="g")
        left = panel(body, padx=18, pady=16)
        left.grid(row=0, column=0, sticky="nsew", padx=(0, 7))
        right = panel(body, padx=18, pady=16)
        right.grid(row=0, column=1, sticky="nsew", padx=(7, 0))
        self.cal_label = label(left, "", 18, INK, True)
        self.cal_label.pack(fill="x")
        self.cal = tk.Text(
            left,
            font=font(14),
            wrap="char",
            height=5,
            width=22,
            padx=10,
            pady=6,
            spacing1=3,
            spacing3=3,
            bg=SOFT,
            fg=BODY,
            relief="flat",
        )
        self.cal.tag_config("t", font=font(14, True), foreground=TEAL)
        self.cal.pack(fill="both", expand=True, pady=(9, 12))
        label(left, "课程通知", 18, INK, True).pack(fill="x")
        label(left, "可编辑原文。用句号或换行分开不同事项。", 13, DIM).pack(fill="x", pady=(4, 7))
        self.text = tk.Text(
            left,
            font=font(15),
            height=6,
            width=23,
            wrap="char",
            padx=10,
            pady=8,
            relief="flat",
            bg=PAPER,
            fg=INK,
            spacing2=5,
            highlightthickness=1,
            highlightbackground="#bacdd0",
            highlightcolor=TEAL,
            undo=True,
        )
        self.text.pack(fill="both", expand=True)
        controls = panel(left)
        controls.pack(fill="x", pady=(11, 0))
        btn(controls, "恢复原文", self.restore).pack(side="left")
        btn(controls, "核对通知", self.analyze, True).pack(side="right")
        self.heading = label(right, "核对结果", 18, INK, True)
        self.heading.pack(fill="x")
        self.note = label(right, "", 13, DIM, wraplength=420)
        self.note.pack(fill="x", pady=(5, 8))
        footer = panel(right)
        footer.pack(side="bottom", fill="x", pady=(10, 0))
        self.button = btn(footer, "确认写入", self.save, True)
        self.button.pack(side="right")
        self.total = label(footer, "", 14, TEAL, True)
        self.total.pack(side="left")
        self.warn = label(right, "", 14, ORANGE, True, bg=ALERT, padx=9, pady=10, wraplength=430)
        self.warn.pack(side="bottom", fill="x", pady=(8, 0))
        section = panel(right)
        section.pack(fill="both", expand=True)
        self.canvas = tk.Canvas(
            section, width=260, height=170, bg=PAPER, bd=0, highlightthickness=0
        )
        scroll = ttk.Scrollbar(section, orient="vertical", command=self.canvas.yview)
        self.canvas.configure(yscrollcommand=scroll.set)
        scroll.pack(side="right", fill="y")
        self.canvas.pack(side="left", fill="both", expand=True)
        self.rows = panel(self.canvas)
        item = self.canvas.create_window(0, 0, anchor="nw", window=self.rows)
        self.rows.bind(
            "<Configure>", lambda _: self.canvas.configure(scrollregion=self.canvas.bbox("all"))
        )
        self.canvas.bind("<Configure>", lambda e: self.canvas.itemconfigure(item, width=e.width))
        root.bind("<MouseWheel>", self.wheel, add="+")
        self.text.bind("<<Modified>>", self.changed)
        self.role.trace_add("write", self.changed)
        root.bind("<Control-Return>", lambda _: self.analyze())
        self.switch("A")
        self.tick = root.after(900, self.poll)

    def toolbar(self, choose):
        btn(choose, "重置本题", self.reset).pack(side="right")

    def wheel(self, event):
        if str(event.widget).startswith(str(self.canvas)):
            self.canvas.yview_scroll(-1 if event.delta > 0 else 1, "units")

    def inputs(self):
        return (self.text.get("1.0", "end-1c").strip(), self.role.get().strip())

    def status(self, msg, error=False):
        self.banner.config(text=msg, fg=ORANGE if error else TEAL)

    def changed(self, *_):
        if self.text.edit_modified():
            self.text.edit_modified(False)
        if self.p and self.inputs() != self.input_at_preview:
            self.invalidate("通知或组别已更改，请重新核对。")

    def invalidate(self, msg):
        self.p = None
        self.checks = {}
        clear(self.rows)
        self.note.config(text=msg)
        self.heading.config(text="核对结果")
        self.warn.config(text="要核对这次变化，请点击左侧“核对通知”。", fg=DIM, bg=SOFT)
        self.total.config(text="")
        self.button.config(state="disabled", text="确认写入")

    def show_calendar(self, s):
        self.state = s
        self.cal_label.config(text=f"{s['year']} 年日历   /   已有 {len(s['events'])} 条")
        self.cal.config(state="normal")
        self.cal.delete("1.0", "end")
        for e in s["events"]:
            self.cal.insert("end", describe(e) + "     ", "t")
            self.cal.insert("end", e["title"] + "\n")
        self.cal.config(state="disabled")

    def switch(self, case):
        self.case = case
        self.show_calendar(self.store.get(case))
        self.restore()

    def restore(self):
        self.role.set(self.state["role"])
        self.text.delete("1.0", "end")
        self.text.insert("1.0", self.state["notice"])
        self.text.edit_reset()
        self.text.edit_modified(False)
        self.status("")
        self.analyze()

    def reset(self):
        if messagebox.askyesno(
            "重置当前测试日历",
            "确认恢复这道题的起始数据？本题已确认的变更将被清除。",
            parent=self.root,
        ):
            self.store.reset(self.case)
            self.switch(self.case)

    def poll(self):
        try:
            s = self.store.get(self.case)
            if self.state["revision"] != s["revision"]:
                self.show_calendar(s)
                self.invalidate("另一端已更新。请重新核对后再确认。")
                self.status("已读回另一端的变更")
        except sqlite3.Error:
            self.status("读取失败，保留上次结果", True)
        self.tick = self.root.after(900, self.poll)

    def analyze(self):
        try:
            self.show_calendar(self.store.get(self.case))
            text, role = self.inputs()
            self.p = self.store.propose(self.case, text, role, self.state["revision"])
            self.input_at_preview = (text, role)
            self.status("")
            self.render()
        except (ValueError, sqlite3.Error, OSError) as exc:
            self.invalidate(str(exc))

    def render(self):
        clear(self.rows)
        self.checks = {}
        self.canvas.yview_moveto(0)
        self.heading.config(text=f"核对结果   /   {len(self.p['rows'])} 项")
        self.note.config(text="只写入打勾的建议。原文列在每条建议下方。")
        self.root.update_idletasks()
        width = max(370, self.canvas.winfo_width() - 32)
        for row in self.p["rows"]:
            kind = row["kind"]
            active = kind in EDIT
            color = TEAL if active else (ORANGE if kind == "review" else DIM)
            frame = panel(self.rows, SOFT if active else PAPER, padx=9, pady=7)
            frame.pack(fill="x", pady=(0, 6))
            title = LABEL[kind] + "    " + row["title"]
            if active:
                v = tk.BooleanVar(value=True)
                self.checks[row["id"]] = v
                tk.Checkbutton(
                    frame,
                    text=title,
                    variable=v,
                    command=self.projected,
                    font=font(15, True),
                    anchor="w",
                    fg=color,
                    activeforeground=color,
                    bg=frame["bg"],
                    activebackground=frame["bg"],
                    wraplength=width - 30,
                    justify="left",
                    padx=0,
                    pady=0,
                    highlightthickness=0,
                    bd=0,
                ).pack(fill="x")
            else:
                label(frame, title, 15, color, True, wraplength=width).pack(fill="x")
            detail = describe(row["after"] or row["before"])
            if kind == "move":
                detail = describe(row["before"]) + "  →  " + detail
            if detail:
                label(frame, detail, 14, INK, True, wraplength=width).pack(fill="x", pady=(3, 0))
            label(frame, row["reason"], 13, color, wraplength=width).pack(fill="x", pady=(3, 0))
            label(frame, "原句    " + row["source"], 13, DIM, wraplength=width).pack(
                fill="x", pady=(3, 0)
            )
        self.projected()

    def selected(self):
        return [i for i, v in self.checks.items() if v.get()]

    def projected(self):
        if not self.p:
            return
        ids = self.selected()
        projected = project(self.state["events"], self.p["rows"], ids)
        clash = conflicts(projected)
        if clash:
            msg = conflict_text(clash[0])
            if len(clash) > 1:
                msg += f"  等 {len(clash)} 处"
            self.warn.config(text=msg, fg=ORANGE, bg=ALERT)
        else:
            self.warn.config(text="未发现定时活动重叠。截止时刻和全天项不计入。", fg=TEAL, bg=OK)
        self.total.config(text=f"已选 {len(ids)} 项   /   确认后共 {len(projected)} 条")
        self.button.config(
            state="normal" if ids else "disabled", text="确认写入" if self.checks else "无可写变更"
        )

    def save(self):
        if not self.p or self.inputs() != self.input_at_preview or not self.selected():
            return
        try:
            r = self.store.apply(self.case, self.p["ticket"], self.selected())
            self.analyze()
            self.status(f"已保存    改期 {r['moved']} 条    补记 {r['added']} 条")
        except (sqlite3.Error, ValueError, OSError) as e:
            self.status("未确认写入，请重新核对", True)
            self.invalidate(str(e))


def run(store, server=None):
    root = tk.Tk()
    Desktop(root, store, server)
    root.mainloop()
