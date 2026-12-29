"""Real loopback model transport and Embedded project preview/receipt lifecycle."""
import base64
import json
import os
import subprocess
import sys
import tempfile
import time
import threading
import unittest
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

from pace.embedded import Embedded
from pace.provider import _dpapi

TEXT = "请创建一条项目「图纸验收」，描述为核对图纸"
ROWS = {"note": [{"id": 1, "title": "UNRELATED_NOTE_PRIVATE"}],
        "project": [{"id": 1, "title": "已有项目"}], "countdown": []}


def preview(action="create", target="", title="图纸验收", detail="核对图纸"):
    return dict(notes="", changes=[], query_again=None, workspace_query=None,
                workspace_preview=dict(action=action, target=target, title=title, detail=detail))


def workspace_query():
    return dict(notes="", changes=[], query_again=None, workspace_preview=None,
                workspace_query=dict(entity="project", keyword="已有项目"))


def wire(mode, i, value):
    if value is None:
        return None
    if mode == "anthropic_messages":
        content = ([dict(type="text", text=value)] if isinstance(value, str) else
                   [dict(type="tool_use", id=f"tool_{i}", name="calendar_step", input=value)])
        return dict(type="message", role="assistant", stop_reason="end_turn" if isinstance(value,str) else "tool_use", content=content)
    if mode == "responses":
        output = ([dict(type="message", content=[dict(type="output_text", text=value)])] if isinstance(value,str)
                  else [dict(type="function_call", call_id=f"tool_{i}",name="calendar_step",arguments=json.dumps(value))])
        return dict(status="completed",output=output)
    message = dict(content=value) if isinstance(value,str) else dict(content="",tool_calls=[
        dict(id=f"tool_{i}",type="function",function=dict(name="calendar_step",arguments=json.dumps(value)))])
    return dict(choices=[dict(message=message)])


@contextmanager
def fixture(mode, script):
    requests = []
    class Handler(BaseHTTPRequestHandler):
        def log_message(self,*_): pass
        def do_POST(self):
            body=json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            i=len(requests)
            requests.append(body)
            value=script[i]
            if callable(value): value=value()
            response=wire(mode,i,value)
            raw=json.dumps(response if response is not None else dict(error="fixture")).encode()
            self.send_response(200 if response is not None else 500)
            self.send_header("Content-Type","application/json")
            self.send_header("Content-Length",str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)
    server=ThreadingHTTPServer(("127.0.0.1",0),Handler)
    worker=threading.Thread(target=server.serve_forever,daemon=True)
    worker.start()
    try:
        with tempfile.TemporaryDirectory() as folder:
            secret=base64.b64encode(_dpapi(b"synthetic-key")).decode() if os.name=="nt" else ""
            Path(folder,"provider.json").write_text(json.dumps(dict(provider="custom",
                baseUrl=f"http://127.0.0.1:{server.server_port}/v1",model="synthetic",secret=secret,protocol=mode)))
            yield Embedded(folder),requests,folder
    finally:
        server.shutdown();server.server_close();worker.join()


def start(app,text=TEXT):
    result=app.dispatch("assistant_preview",dict(text=text,group="",events=[],previous=None,range=None,
                                             workspace=ROWS,workspace_mutations=True))
    state=app.dispatch("assistant_state",{})
    header=dict(thread=state["current"],version=state["workspaceVersion"],token=result["workspace_token"])
    return result,header


class ProjectAgentPreviewTest(unittest.TestCase):
    def test_three_protocol_preview_error_then_receipt_then_exact_continuation(self):
        for mode in ("chat_completions","responses","anthropic_messages"):
            with self.subTest(mode=mode), fixture(mode,[preview(title="杜撰"),preview(),"可以接着整理验收任务。"]) as (app,requests,folder):
                result,header=start(app)
                self.assertEqual(len(requests),2)
                self.assertEqual(result["editable"],[])
                self.assertEqual(result["workspace_proposal"]["entity"],"project")
                self.assertEqual(result["workspace_proposal"]["title"],"图纸验收")
                self.assertEqual(app.dispatch("workspace_agent_check",header),{"valid":True})
                self.assertEqual(app.memory.workspace_context("默认")[1],[])
                receipt={**header,"entity":"project","action":"create","ids":[9]}
                # Simulated Flutter verified callback: this endpoint is not a model tool.
                saved=app.dispatch("workspace_agent_receipt",receipt)
                self.assertEqual(len(requests),2) # durable receipt acknowledged before model call
                self.assertIn("本机已保存",saved["receipt"])
                with self.assertRaises(ValueError): app.dispatch("workspace_agent_receipt",receipt)
                summary=dict(thread="默认",version=saved["version"],token=saved["continue_token"])
                continued=app.dispatch("workspace_agent_continue",summary)
                self.assertTrue(continued["continued"])
                self.assertEqual(len(requests),3)
                self.assertIn("整理验收任务",continued["summary"])
                with self.assertRaises(ValueError):app.dispatch("workspace_agent_continue",summary)
                self.assertEqual(len(requests),3)
                self.assertEqual(app.memory.workspace_context("默认")[1][0]["ids"],[9])
                self.assertEqual(requests[0]["tools"],requests[1]["tools"])
                self.assertEqual(requests[1]["tools"],requests[2]["tools"])
                key="input" if mode=="responses" else "messages"
                for i in (1,2):
                    self.assertEqual(requests[i][key][:len(requests[i-1][key])],requests[i-1][key])
                if mode=="anthropic_messages":
                    last=requests[2]["messages"][-1]["content"][0]
                    self.assertEqual(last["tool_use_id"],"tool_1")
                    feedback=json.loads(last["content"])
                elif mode=="responses":
                    last=requests[2]["input"][-1]
                    self.assertEqual(last["call_id"],"tool_1")
                    feedback=json.loads(last["output"])
                else:
                    last=requests[2]["messages"][-1]
                    self.assertEqual(last["tool_call_id"],"tool_1")
                    feedback=json.loads(last["content"])
                self.assertEqual(feedback,dict(ok=True,state="saved",entity="project",action="create",count=1))
                self.assertNotIn("UNRELATED_NOTE_PRIVATE",json.dumps(requests))
                self.assertNotIn(saved["continue_token"],json.dumps(requests))

    def test_windows_jsonl_actual_process_receipt_then_progressful_resume(self):
        with fixture("responses",[preview(),"建议下一步核对任务。"]) as (_,requests,folder):
            process=subprocess.Popen([sys.executable,"-X","utf8","-m","pace.embedded","--folder",folder],
                                     stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE,
                                     text=True,encoding="utf8")
            def send(op,body,run=None):
                packet=dict(op=op,body=body)
                if run is not None: packet["runId"]=run
                process.stdin.write(json.dumps(packet,ensure_ascii=False)+"\n")
                process.stdin.flush()
                progress=[]
                while True:
                    line=process.stdout.readline()
                    if not line: self.fail("embedded helper closed unexpectedly")
                    value=json.loads(line)
                    if "agentProgress" in value: progress.append(value["agentProgress"])
                    else: return value,progress
            try:
                result,progress=send("assistant_preview",dict(text=TEXT,group="",events=[],previous=None,range=None,
                    workspace=ROWS,workspace_mutations=True),run=10)
                self.assertTrue(progress)
                state,_=send("assistant_state",{})
                saved,_=send("workspace_agent_receipt",dict(thread="默认",version=state["workspaceVersion"],
                    token=result["workspace_token"],entity="project",action="create",ids=[9]))
                self.assertEqual(len(requests),1)
                summary,progress=send("workspace_agent_continue",dict(thread="默认",version=saved["version"],
                    token=saved["continue_token"]),run=11)
                self.assertTrue(summary["continued"])
                self.assertEqual(progress,[dict(runId=11,phase="planning",step=2)])
                self.assertEqual(len(requests),2)
            finally:
                process.stdin.close()
                process.wait(timeout=10)
                process.stdout.close(); process.stderr.close()

    def test_tiny_budget_and_late_summary_do_not_change_saved_receipt(self):
        with fixture("chat_completions",[preview()]) as (app,requests,_):
            _,header=start(app)
            saved=app.dispatch("workspace_agent_receipt",{**header,"entity":"project","action":"create","ids":[9]})
            self.assertGreater(saved["continue_budget_ms"],3000)
            app.ready_workspace_summary["deadline"]=time.monotonic()+1
            body=dict(thread="默认",version=saved["version"],token=saved["continue_token"])
            self.assertFalse(app.dispatch("workspace_agent_continue",body)["continued"])
            self.assertEqual(len(requests),1)
            self.assertIn("本机已保存",saved["receipt"])
        def slow_summary():
            time.sleep(3.25)
            return "过期总结"
        with fixture("responses",[preview(),slow_summary]) as (app,requests,_):
            _,header=start(app)
            saved=app.dispatch("workspace_agent_receipt",{**header,"entity":"project","action":"create","ids":[9]})
            app.ready_workspace_summary["deadline"]=time.monotonic()+3.1
            body=dict(thread="默认",version=saved["version"],token=saved["continue_token"])
            result=app.dispatch("workspace_agent_continue",body)
            self.assertEqual(len(requests),2)
            self.assertFalse(result["continued"])
            self.assertEqual(result["summary"],"")
            self.assertIn("本机已保存",saved["receipt"])

    def test_edit_receipt_id_bound_and_cancel_restart_and_summary_failure(self):
        text="请修改项目「已有项目」描述为核对图纸"
        with fixture("chat_completions",[workspace_query(),preview("edit","已有项目","","核对图纸")]) as (app,requests,folder):
            result,header=start(app,text)
            with self.assertRaises(ValueError):
                app.dispatch("workspace_agent_receipt",{**header,"entity":"project","action":"edit","ids":[99]})
            self.assertEqual(app.dispatch("workspace_agent_check",header),{"valid":False})
            self.assertEqual(app.memory.workspace_context("默认")[1],[])
        for mode in ("chat_completions","responses","anthropic_messages"):
            with self.subTest(mode=mode), fixture(mode,[preview(),None]) as (app,requests,folder):
                result,header=start(app)
                with self.assertRaises(ValueError): Embedded(folder).dispatch("workspace_agent_receipt",
                        {**header,"entity":"project","action":"create","ids":[9]})
                self.assertEqual(app.dispatch("workspace_agent_check",header),{"valid":True})
                saved=app.dispatch("workspace_agent_receipt",{**header,"entity":"project","action":"create","ids":[9]})
                summary=dict(thread="默认",version=saved["version"],token=saved["continue_token"])
                self.assertFalse(app.dispatch("workspace_agent_continue",summary)["continued"])
                self.assertIn("本机已保存",saved["receipt"])
                self.assertEqual(app.memory.workspace_context("默认")[1][0]["ids"],[9])
        with fixture("chat_completions",[preview()]) as (app,requests,folder):
            _,header=start(app)
            app.dispatch("workspace_agent_cancel",{"token":header["token"]})
            with self.assertRaises(ValueError):
                app.dispatch("workspace_agent_receipt",{**header,"entity":"project","action":"create","ids":[9]})
            self.assertEqual(len(requests),1)
