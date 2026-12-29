"""Synthetic cross-domain agent registry tests on real Windows helper wires."""
import json
import tempfile
import unittest
from pathlib import Path
from pace.workspace_registry import WorkspaceRegistry
from pace.memory_store import MemoryStore
import test_agent_harness as harness
from test_agent_harness import query, proposal
import test_anthropic_messages as anthropic
from test_anthropic_messages import call as anthropic_call

TEXT = "结合项目图纸、笔记图纸和日程，2027年1月2日20点新建任务提交"
ROWS = dict(project=[dict(id=1,title="图纸复核"),dict(id=2,title="OTHER_PROJECT_PRIVATE")],
            note=[dict(id=1,title="图纸需求"),dict(id=2,title="OTHER_NOTE_PRIVATE"),
                  dict(id=3,title="图纸 password: secret")],
            countdown=[dict(id=1,title="OTHER_COUNTDOWN_PRIVATE",date="2027-01-20")])


def workspace(entity, keyword):
    return dict(notes="", changes=[], query_again=None, workspace_query=dict(entity=entity, keyword=keyword))


class WorkspaceRegistryTest(unittest.TestCase):
    def test_three_actual_protocols_one_registry_retry_read_calendar_preview(self):
        script = [workspace("project", ""), workspace("project","图纸"), workspace("note","图纸"),
                  dict(query("2027-01-01","2027-01-02"),workspace_query=None),
                  dict(proposal(3),workspace_query=None)]
        for mode in ("chat_completions", "responses", "anthropic_messages"):
            with self.subTest(mode=mode):
                if mode == "anthropic_messages":
                    requests, frames, result, state = anthropic.AnthropicMessagesTest().helper(
                        [anthropic_call(i,args) for i,args in enumerate(script)], workspace=ROWS,text=TEXT)
                    requests = [r["data"] for r in requests]
                    outputs = [x for m in requests[-1]["messages"] for x in m["content"]
                               if x.get("type") == "tool_result"]
                    payloads = [json.loads(x["content"]) for x in outputs]
                    self.assertTrue(outputs[0]["is_error"])
                else:
                    requests, frames, result, state = harness.AgentHarnessTest().run_helper(
                        mode,script,TEXT,workspace=ROWS)
                    requests = [r[1] for r in requests]
                    outputs = [x for x in requests[-1]["input" if mode == "responses" else "messages"]
                               if x.get("type") == "function_call_output" or x.get("role") == "tool"]
                    payloads = [json.loads(x["output"] if mode == "responses" else x["content"]) for x in outputs]
                for req in requests:
                    self.assertEqual(req["tools"], requests[0]["tools"])
                self.assertFalse(payloads[0]["ok"])
                self.assertEqual(payloads[1]["items"],[ROWS["project"][0]])
                self.assertEqual(payloads[2]["items"],[ROWS["note"][0]])
                self.assertEqual(len(payloads[3]),2)
                raw = json.dumps(requests,ensure_ascii=False)
                for forbidden in ("OTHER_PROJECT_PRIVATE","OTHER_NOTE_PRIVATE","OTHER_COUNTDOWN_PRIVATE","password: secret"):
                    self.assertNotIn(forbidden,raw)
                self.assertNotIn("图纸复核",json.dumps(requests[0],ensure_ascii=False))
                self.assertEqual(result.get("editable"),[0],result)
                self.assertEqual(result["calendar_write"]["state"],"not_written")
                self.assertTrue(any(f["agentProgress"]["phase"] == "reading_workspace" for f in frames))
                self.assertTrue(any(f["agentProgress"]["phase"] == "retrying" for f in frames))
                self.assertEqual(len(requests),5)
                self.assertEqual(state.get("agentRegistry"),1)

    def test_ambiguous_target_rejects_calendar_plan_then_asks_user(self):
        rows=dict(ROWS,project=[dict(id=1,title="图纸甲"),dict(id=2,title="图纸乙")])
        script=[workspace("project","图纸"),workspace("note","找不到"),
                dict(query("2027-01-01","2027-01-02"),workspace_query=None),
                dict(proposal(3),workspace_query=None),"项目图纸有多个，笔记没有匹配。请问选择哪一项？"]
        for mode in ("chat_completions","responses","anthropic_messages"):
            with self.subTest(mode=mode):
                if mode == "anthropic_messages":
                    from test_anthropic_messages import answer
                    wire=[anthropic_call(i,args) if isinstance(args,dict) else answer(args) for i,args in enumerate(script)]
                    requests,_,result,_=anthropic.AnthropicMessagesTest().helper(wire,workspace=rows,text=TEXT+" 找不到")
                    output=requests[-1]["data"]["messages"][-1]["content"][0]
                    self.assertTrue(output["is_error"])
                    feedback=output["content"]
                else:
                    requests,_,result,_=harness.AgentHarnessTest().run_helper(mode,script,TEXT+" 找不到",workspace=rows)
                    req=requests[-1][1]
                    feedback=req["input"][-1]["output"] if mode=="responses" else req["messages"][-1]["content"]
                self.assertEqual(len(requests),5)
                self.assertIn("跨资料查询",json.loads(feedback)["error"])
                self.assertEqual(result["rows"],[])
                self.assertEqual(result["editable"],[])
                self.assertIn("请问选择哪一项",result["notes"])

    def test_followup_actual_helper_does_not_replay_private_metadata_turn(self):
        # The first response intentionally contains an approved title; display
        # history keeps it, but a second non-opt-in model request must not.
        script=[workspace("project","图纸"),"匹配项目图纸复核", "普通问题回复"]
        text="查看项目图纸 PRIVATE_USER"
        for mode in ("chat_completions", "responses", "anthropic_messages"):
            with self.subTest(mode=mode):
                if mode == "anthropic_messages":
                    from test_anthropic_messages import answer
                    wire=[anthropic_call(0,script[0]),answer(script[1]),answer(script[2])]
                    requests,_,result,state=anthropic.AnthropicMessagesTest().helper(wire,workspace=ROWS,text=text,followup="普通问题")
                    req=requests[-1]["data"]
                else:
                    requests,_,result,state=harness.AgentHarnessTest().run_helper(mode,script,text,workspace=ROWS,followup="普通问题")
                    req=requests[-1][1]
                self.assertEqual(len(requests),3)
                raw=json.dumps(req,ensure_ascii=False)
                self.assertNotIn("PRIVATE_USER",raw)
                self.assertNotIn("图纸复核",raw)
                self.assertNotIn("workspace_query",raw)
                self.assertIn("普通问题",raw)
                self.assertIn("普通问题回复",result["notes"])
                self.assertIn("图纸复核",json.dumps(state,ensure_ascii=False))

    def test_empty_keyword_requires_explicit_unquoted_category_list(self):
        for text in ("结合项目图纸和日程", "参照「列出所有项目」笔记", "不要列出所有项目",
                     "列出所有笔记，结合项目图纸和日程", "查看项目图纸以及所有项目事项"):
            with self.subTest(text=text), self.assertRaises(ValueError):
                WorkspaceRegistry(ROWS,text).query(dict(entity="project",keyword=""))
        result=WorkspaceRegistry(ROWS,"列出所有项目，结合最近日程").query(dict(entity="project",keyword=""))
        self.assertEqual(json.loads(result)["items"],ROWS["project"])

    def test_local_query_bounds_and_private_turn_not_replayed(self):
        q=WorkspaceRegistry(ROWS,"查看项目图纸，列出所有倒数日")
        self.assertEqual(json.loads(q.query(dict(entity="project",keyword="图纸")))["items"],[ROWS["project"][0]])
        with self.assertRaises(ValueError): q.query(dict(entity="project",keyword="图纸"))
        with self.assertRaises(ValueError): q.query(dict(entity="note",keyword=""))
        self.assertEqual(json.loads(q.query(dict(entity="countdown",keyword="")))["items"],ROWS["countdown"])
        rows=dict(ROWS,note=[dict(id=i+1,title="图纸"+str(i)) for i in range(11)])
        with self.assertRaises(ValueError): WorkspaceRegistry(rows,"查看笔记图纸").query(dict(entity="note",keyword="图纸"))
        # A prior opt-in's user and model prose remain visible but are removed
        # from later provider history even on a subsequent app restart.
        with tempfile.TemporaryDirectory() as folder:
            path=Path(folder,"m.db")
            store=MemoryStore(path,account=True)
            store.append("默认","普通问题","普通回复",calendar_edits=0)
            store.append("默认","合成资料问题","图纸复核",calendar_edits=0,private_context=True)
            store=MemoryStore(path,account=True)
            self.assertEqual(len(store.history("默认",include_workspace=False)),1)
            self.assertEqual(len(store.history("默认",display=True)),4)
