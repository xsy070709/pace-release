package com.pace.pace;

import android.content.SharedPreferences;
import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;
import org.junit.BeforeClass;
import org.junit.Test;

import java.io.ByteArrayInputStream;
import java.io.ByteArrayOutputStream;
import java.io.InputStream;
import java.io.OutputStream;
import java.lang.reflect.InvocationTargetException;
import java.lang.reflect.Method;
import java.lang.reflect.Proxy;
import java.net.HttpURLConnection;
import java.net.URL;
import java.net.URLConnection;
import java.net.URLStreamHandler;
import java.nio.charset.StandardCharsets;
import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;

import static org.junit.Assert.*;

/** Exercises the Android assistant against an in-process model transport. */
public class LocalAssistantProtocolTest {
    private static final ArrayDeque<JSONObject> responses = new ArrayDeque<>();
    private static final List<JSONObject> requests = new ArrayList<>();
    private static final List<String> endpoints = new ArrayList<>();
    private static final List<String> authorization = new ArrayList<>();
    private static LocalAssistant assistant;
    private static Method callModel;
    private static Method automaticMemory;
    private static boolean responseMode;
    private static boolean subscriptionMode;
    private static boolean explicitProtocol;

    @BeforeClass
    public static void setup() throws Exception {
        URL.setURLStreamHandlerFactory(protocol -> !protocol.equals("https") ? null : new URLStreamHandler() {
            @Override protected URLConnection openConnection(URL url) {
                return new HttpURLConnection(url) {
                    final ByteArrayOutputStream request = new ByteArrayOutputStream();
                    @Override public void connect() {}
                    @Override public void disconnect() {}
                    @Override public boolean usingProxy() { return false; }
                    @Override public OutputStream getOutputStream() { return request; }
                    @Override public int getResponseCode() { return 200; }
                    @Override public InputStream getInputStream() {
                        try {
                            return mockResponse();
                        } catch (JSONException error) {
                            throw new AssertionError("Invalid JSON in the mock exchange", error);
                        }
                    }
                    private InputStream mockResponse() throws JSONException {
                        requests.add(new JSONObject(request.toString(StandardCharsets.UTF_8)));
                        endpoints.add(getURL().toString());
                        authorization.add(getRequestProperty("Authorization"));
                        JSONObject next = responses.removeFirst();
                        JSONObject response = responseMode || subscriptionMode ? next : new JSONObject().put("choices", new JSONArray()
                            .put(new JSONObject().put("message", next)));
                        String wire = subscriptionMode ? "data: " + new JSONObject().put("type", "response.completed").put("response", response) + "\n\ndata: [DONE]\n\n" : response.toString();
                        return new ByteArrayInputStream(wire.getBytes(StandardCharsets.UTF_8));
                    }
                };
            }
        });
        SharedPreferences prefs = (SharedPreferences) Proxy.newProxyInstance(
            SharedPreferences.class.getClassLoader(), new Class<?>[]{SharedPreferences.class},
            (proxy, method, args) -> method.getName().equals("getString")
                ? (args[0].equals("provider") && subscriptionMode ? "chatgpt"
                   : args[0].equals("chatgpt_model") ? "example-model"
                   : args[0].equals("base") ? "https://assistant.test/v1" + (responseMode && !explicitProtocol ? "/responses" : "")
                   : args[0].equals("protocol") && explicitProtocol ? "responses"
                   : args[0].equals("model") ? "test-model" : args[1]) : null);
        assistant = new LocalAssistant(prefs, null);
        callModel = LocalAssistant.class.getDeclaredMethod("callModel", String.class, List.class,
            JSONArray.class, JSONObject.class, String.class);
        callModel.setAccessible(true);
        automaticMemory = LocalAssistant.class.getDeclaredMethod("automaticMemory", String.class);
        automaticMemory.setAccessible(true);
    }

    private static JSONObject call(String name, String id, JSONObject args) throws JSONException {
        return new JSONObject().put("id", id).put("type", "function").put("function",
            new JSONObject().put("name", name).put("arguments", args.toString()));
    }

    private static JSONObject message(JSONObject call) throws JSONException {
        return new JSONObject().put("tool_calls", new JSONArray().put(call));
    }

    @SuppressWarnings("unchecked")
    private Map<String, Object> run(String text, List<?> events, JSONArray history) throws Exception {
        requests.clear();
        endpoints.clear();
        authorization.clear();
        return (Map<String, Object>) callModel.invoke(assistant, text, events, history, new JSONObject(), "test-key");
    }

    private Map<String, Object> run() throws Exception {
        return run("1月1日晚上八点创建提交任务", List.of(), new JSONArray());
    }

    @Test
    public void unstructuredReplyCannotWriteOrExposeHistoryHandles() throws Exception {
        responseMode = false;
        subscriptionMode = false;
        responses.clear();
        JSONArray history = new JSONArray().put(new JSONObject().put("role", "assistant")
            .put("text", "早上好").put("calendar_turn", "local-only")
            .put("calendar_write", new JSONObject().put("state", "saved")));
        for (String text : List.of("把答辩放到12月23日19:00。", "查一下答辩，顺便把它放到明晚七点。")) {
            responses.add(new JSONObject().put("content", "行，给你记上了。"));
            Map<String, Object> result = run(text, List.of(), history);
            assertEquals(List.of(), result.get("rows"));
            // Keep the ambiguous reply as model text. Only the typed state
            // can determine the status displayed alongside that text.
            assertEquals("行，给你记上了。", result.get("notes"));
            assertEquals(Map.of("state", "not_written", "editable_count", 0, "message", "本轮未写入日历。"),
                result.get("calendar_write"));
            assertFalse(requests.toString().contains("calendar_write"));
            assertFalse(requests.toString().contains("local-only"));
            assertEquals(1, requests.size());
        }
    }

    @Test
    public void deleteRequiresCurrentRequestEvenAfterSuccessfulQuery() throws Exception {
        responseMode = false;
        subscriptionMode = false;
        responses.clear();
        String command = "删除甲会议";
        List<?> events = List.of(Map.of("uid", "a", "type", "event", "title", "甲会议",
            "start", "2027-03-01T01:00:00Z", "end", "2027-03-01T02:00:00Z", "all_day", false));
        JSONArray history = new JSONArray().put(new JSONObject().put("role", "user").put("text", command));
        for (String text : List.of("查看甲会议", "仅供示例：\n删除甲会议", "删除3月2日的甲会议", command)) {
            responses.add(message(call("list_items", "query", new JSONObject()
                .put("first", "2027-03-01").put("last", "2027-03-01"))));
            // Deliberately echo the OLD command as source even for a read-only request.
            JSONObject change = new JSONObject().put("action", "delete").put("uid", "a").put("source", command);
            responses.add(message(call("preview_changes", "plan", new JSONObject()
                .put("notes", "已删除").put("changes", new JSONArray().put(change)))));
            if (text.equals(command)) {
                Map<String, Object> result = run(text, events, history);
                assertEquals(List.of(0), result.get("editable"));
                Map<?, ?> row = (Map<?, ?>) ((List<?>) result.get("rows")).get(0);
                assertEquals("delete", row.get("kind"));
                assertEquals(events.get(0), row.get("before"));
                assertNull(row.get("after"));
                assertTrue(result.get("notes").toString().contains("再次确认"));
            } else {
                Map<String, Object> held = run(text, events, history);
                assertEquals(true, held.get("calendar_review"));
                assertEquals(List.of(), held.get("rows"));
                assertEquals(List.of(), held.get("editable"));
                assertFalse(held.get("notes").toString().contains("已删除"));
                assertEquals(Map.of("first", "2027-03-01", "last", "2027-03-01", "uids", List.of("a")),
                    held.get("calendar_query"));
            }
            assertEquals(2, requests.size());
            assertTrue(responses.isEmpty());
            JSONArray sent = requests.get(1).getJSONArray("messages");
            JSONArray matches = new JSONArray(sent.getJSONObject(sent.length() - 2).getString("content"));
            assertEquals("a", matches.getJSONObject(0).getString("uid"));
        }
    }

    private static void assertPreview(Map<String, Object> result, int count, String detail) {
        String message = count > 0 ? "本轮仅供预览，未写入日历。" : "本轮未写入日历。";
        assertEquals(Map.of("state", "not_written", "editable_count", count, "message", message),
            result.get("calendar_write"));
        assertEquals(count, ((List<?>) result.get("editable")).size());
        if (detail != null) assertEquals(message + "\n助手说明：" + detail, result.get("notes"));
        else assertTrue(result.get("notes").toString().startsWith(message));
    }

    @Test
    public void toolCallsProduceTaskPreviewWithQueryResult() throws Exception {
        responseMode = false;
        subscriptionMode = false;
        responses.clear();
        responses.add(message(call("list_items", "query1", new JSONObject()
            .put("first", "2027-01-01").put("last", "2027-01-01"))));
        JSONObject change = new JSONObject().put("action", "add").put("title", "提交")
            .put("type", "task").put("start", "2027-01-01T12:00:00Z")
            .put("end", "2027-01-01T12:00:00Z").put("source", "提交任务");
        responses.add(message(call("preview_changes", "preview1", new JSONObject()
            .put("notes", "请确认").put("changes", new JSONArray().put(change)))));
        Map<String, Object> result = run();
        assertPreview(result, 1, "请确认");
        assertEquals(List.of(0), result.get("editable"));
        Map<?, ?> row = (Map<?, ?>) ((List<?>) result.get("rows")).get(0);
        assertEquals("add", row.get("kind"));
        assertEquals("task", ((Map<?, ?>) row.get("after")).get("type"));
        assertEquals("list_items", requests.get(0).getJSONArray("tools").getJSONObject(0)
            .getJSONObject("function").getString("name"));
        JSONArray secondMessages = requests.get(1).getJSONArray("messages");
        JSONObject toolResult = secondMessages.getJSONObject(secondMessages.length() - 2);
        assertEquals("tool", toolResult.getString("role"));
        assertEquals("query1", toolResult.getString("tool_call_id"));
        assertEquals("[]", toolResult.getString("content"));
    }

    @Test
    public void handlesHarmlessJsonAndRejectsUnqueriedChanges() throws Exception {
        responseMode = false;
        subscriptionMode = false;
        responses.clear();
        responses.add(new JSONObject().put("content", "{\"notes\":\"请问几点？\",\"changes\":[]}"));
        assertPreview(run(), 0, "请问几点？");
        assertEquals(1, requests.size());
        responses.add(new JSONObject().put("content", "{\"notes\":\"已创建\",\"changes\":[{}]}"));
        try {
            run();
            fail("an unqueried mutation must be rejected");
        } catch (InvocationTargetException expected) {
            assertTrue(expected.getCause() instanceof IllegalArgumentException);
        }
    }

    @Test
    public void pendingDeadlineCannotBecomeSelectableOrReportASave() throws Exception {
        responseMode = false;
        subscriptionMode = false;
        responses.clear();
        responses.add(message(call("list_items", "day", new JSONObject()
            .put("first", "2026-12-22").put("last", "2026-12-22"))));
        var task = new JSONObject().put("action", "add").put("type", "task").put("title", "答辩PPT")
            .put("start", "2026-12-22T13:00:00Z").put("end", "2026-12-22T13:00:00Z")
            .put("source", "提交答辩PPT");
        responses.add(message(call("preview_changes", "plan", new JSONObject()
            .put("notes", "已经添加了任务").put("changes", new JSONArray().put(task)))));
        var result = run("各组请在12月22日21:00前提交答辩PPT（时间待确认）。", List.of(), new JSONArray());
        assertTrue(((List<?>) result.get("rows")).isEmpty());
        assertTrue(((List<?>) result.get("editable")).isEmpty());
        assertTrue(result.get("notes").toString().contains("未写入"));
        assertEquals(2, requests.size());
        assertTrue(responses.isEmpty());
        // A missing tool result cannot be a receipt either.
        for (String fake : List.of("已经为你创建了任务", "{\"notes\":\"已成功改期\",\"changes\":[]}")) {
            responses.add(new JSONObject().put("content", fake));
            var empty = run();
            assertTrue(((List<?>) empty.get("editable")).isEmpty());
            assertTrue(empty.get("notes").toString().contains("未写入"));
        }
    }

    @Test
    public void noToolReplyCannotClaimACalendarWrite() throws Exception {
        responseMode = false;
        subscriptionMode = false;
        responses.clear();
        for (String reply : List.of("我把答辩保存好了。", "已经替你保存了答辩。", "搞定啦。",
                "搞定啦，要不要看一下？", "已同步到你的日历。", "处理妥当，您还有别的需要吗？")) {
            String json = new JSONObject().put("notes", reply).put("changes", new JSONArray())
                .put("calendar_write", new JSONObject().put("state", "written").put("editable_count", 99)).toString();
            for (String content : List.of(reply, json)) {
                responses.add(new JSONObject().put("content", content));
                var result = run("答辩改到12月23日19:00，结束于20:00。", List.of(), new JSONArray());
                assertTrue(((List<?>) result.get("editable")).isEmpty());
                String notes = result.get("notes").toString();
                assertTrue(notes.startsWith("本轮未写入日历。"));
                assertFalse(notes.contains(reply));
                assertPreview(result, 0, null);
            }
        }
        String query = "查询到两条已创建的任务。";
        responses.add(new JSONObject().put("content", query));
        assertEquals(query, run("查询已保存的日程", List.of(), new JSONArray()).get("notes"));
    }

    @Test
    public void supportsLegacyJsonQueryAndRejectsUnknownTools() throws Exception {
        responseMode = false;
        subscriptionMode = false;
        responses.clear();
        responses.add(new JSONObject().put("content", "```json\n{\"query\":{\"first\":\"2027-01-01\",\"last\":\"2027-01-01\"}}\n```"));
        responses.add(message(call("preview_changes", "preview2", new JSONObject()
            .put("notes", "当日没有日程").put("changes", new JSONArray()))));
        assertPreview(run(), 0, "当日没有日程");
        assertEquals(2, requests.size());
        responses.add(message(call("delete_everything", "bad", new JSONObject())));
        try {
            run();
            fail("unknown tool calls must be rejected");
        } catch (InvocationTargetException expected) {
            assertTrue(expected.getCause() instanceof IllegalArgumentException);
        }
    }

    @Test
    public void responsesApiUsesFunctionOutputsAndProducesTaskPreview() throws Exception {
        responseMode = true;
        subscriptionMode = false;
        responses.clear();
        responses.add(responseFunction("list_items", "response-query", new JSONObject()
            .put("first", "2027-01-01").put("last", "2027-01-01")));
        JSONObject change = new JSONObject().put("action", "add").put("title", "提交")
            .put("type", "task").put("start", "2027-01-01T12:00:00Z")
            .put("end", "2027-01-01T12:00:00Z").put("source", "提交任务");
        responses.add(responseFunction("preview_changes", "response-plan", new JSONObject()
            .put("notes", "请确认").put("changes", new JSONArray().put(change))));
        assertEquals(List.of(0), run().get("editable"));
        assertFalse(requests.get(0).getBoolean("store"));
        assertEquals("list_items", requests.get(0).getJSONArray("tools").getJSONObject(0).getString("name"));
        JSONArray input = requests.get(1).getJSONArray("input");
        JSONObject result = input.getJSONObject(input.length() - 2);
        assertEquals("function_call_output", result.getString("type"));
        assertEquals("response-query", result.getString("call_id"));
        assertEquals("[]", result.getString("output"));
        responses.add(new JSONObject().put("status", "completed").put("output", new JSONArray().put(
            new JSONObject().put("type", "message").put("content", new JSONArray().put(
                new JSONObject().put("type", "output_text").put("text", "请问几点？"))))));
        assertPreview(run(), 0, "请问几点？");
        responses.add(new JSONObject().put("status", "incomplete").put("output", new JSONArray()));
        try {
            run();
            fail("incomplete Responses API output must be rejected");
        } catch (InvocationTargetException expected) {
            assertTrue(expected.getCause() instanceof IllegalArgumentException);
        }
        responseMode = false;
    }

    @Test
    public void subscriptionUsesStreamingAndAdditionalTools() throws Exception {
        subscriptionMode = true;
        responses.clear();
        responses.add(responseFunction("list_items", "query", new JSONObject()
            .put("first", "2027-01-01").put("last", "2027-01-01")));
        JSONObject change = new JSONObject().put("action", "add").put("title", "提交")
            .put("type", "task").put("start", "2027-01-01T12:00:00Z")
            .put("end", "2027-01-01T12:00:00Z").put("source", "提交任务");
        responses.add(responseFunction("preview_changes", "plan", new JSONObject()
            .put("notes", "请确认").put("changes", new JSONArray().put(change))));
        assertEquals(List.of(0), run().get("editable"));
        JSONObject first = requests.get(0);
        assertTrue(first.getBoolean("stream"));
        assertFalse(first.getBoolean("store"));
        assertEquals("example-model", first.getString("model"));
        assertEquals("https://api.openai.com/v1/responses", endpoints.get(0));
        assertEquals("Bearer test-key", authorization.get(0));
        assertTrue(first.has("instructions"));
        assertFalse(first.has("temperature"));
        assertFalse(first.has("tools"));
        JSONArray firstInput = first.getJSONArray("input");
        assertEquals("additional_tools", firstInput.getJSONObject(0).getString("type"));
        JSONArray secondInput = requests.get(1).getJSONArray("input");
        assertEquals("additional_tools", secondInput.getJSONObject(0).getString("type"));
        assertEquals("additional_tools", secondInput.getJSONObject(secondInput.length() - 2).getString("type"));
        assertEquals("function_call_output", secondInput.getJSONObject(secondInput.length() - 3).getString("type"));
        subscriptionMode = false;
    }

    private static JSONObject agentQuery(String first, String last) throws JSONException {
        return new JSONObject().put("notes", "").put("changes", new JSONArray())
            .put("query_again", new JSONObject().put("first", first).put("last", last));
    }

    private static JSONObject agentPlan(int priority) throws JSONException {
        JSONObject change = new JSONObject().put("action", "add").put("type", "task")
            .put("title", "提交").put("start", "2027-01-02T12:00:00Z").put("end", "2027-01-02T12:00:00Z")
            .put("priority", priority).put("source", "2027年1月2日20点新建任务提交");
        return new JSONObject().put("notes", "请确认").put("changes", new JSONArray().put(change))
            .put("query_again", JSONObject.NULL);
    }

    private static Map<String, Object> agentRun(List<String> progress, List<?> events) throws Exception {
        requests.clear();
        endpoints.clear();
        authorization.clear();
        Method method = LocalAssistant.class.getDeclaredMethod("callModelWithProgress", String.class, List.class,
            JSONArray.class, JSONObject.class, String.class, kotlin.jvm.functions.Function2.class);
        method.setAccessible(true);
        kotlin.jvm.functions.Function2<String, Integer, kotlin.Unit> callback = (phase, step) -> {
            progress.add(phase + ":" + step);
            return kotlin.Unit.INSTANCE;
        };
        @SuppressWarnings("unchecked")
        Map<String, Object> result = (Map<String, Object>) method.invoke(assistant,
            "2027年1月2日20点新建任务提交", events, new JSONArray(), new JSONObject(), "test-key", callback);
        return result;
    }

    @Test
    public void agentLoopUsesStableSchemaAndContinuationsAcrossProtocols() throws Exception {
        for (String mode : List.of("chat", "responses", "subscription")) {
            responseMode = mode.equals("responses");
            explicitProtocol = responseMode;
            subscriptionMode = mode.equals("subscription");
            try {
                responses.clear();
                List<JSONObject> script = List.of(agentQuery("2027-01-01", "2027-07-01"),
                    agentQuery("2027-01-01", "2027-01-01"), agentQuery("2027-01-01", "2027-01-02"),
                    agentPlan(99), agentPlan(3));
                for (int i=0; i<script.size(); i++) {
                    var id = "step_" + i;
                    if (mode.equals("chat")) {
                        responses.add(message(call("calendar_step", id, script.get(i))));
                    } else {
                        var ret = responseFunction("calendar_step", id, script.get(i));
                        if (i == 0) {
                            ret.getJSONArray("output").put(new JSONObject().put("type", "reasoning")
                                .put("id", "rs_1").put("encrypted_content", "opaque-test"));
                            ret.put("usage", new JSONObject().put("input_tokens", 1200).put("output_tokens", 30)
                                .put("input_tokens_details", new JSONObject().put("cached_tokens", 0)));
                        }
                        responses.add(ret);
                    }
                }
                List<?> events = List.of(
                    Map.of("uid", "one", "title", "one", "type", "event", "all_day", false,
                        "start", "2027-01-01T01:00:00Z", "end", "2027-01-01T02:00:00Z"),
                    Map.of("uid", "two", "title", "two", "type", "event", "all_day", false,
                        "start", "2027-01-02T01:00:00Z", "end", "2027-01-02T02:00:00Z"),
                    Map.of("uid", "outside", "title", "outside", "type", "event", "all_day", false,
                        "start", "2027-07-01T01:00:00Z", "end", "2027-07-01T02:00:00Z"));
                List<String> phases = new ArrayList<>();
                var result = agentRun(phases, events);
                assertEquals(mode + " " + result, List.of(0), result.get("editable"));
                assertPreview(result, 1, "请确认");
                assertEquals(5, requests.size());
                assertTrue(phases.contains("retrying:2"));
                assertTrue(phases.contains("retrying:5"));
                assertTrue(phases.contains("reading:3"));
                assertFalse(result.toString().contains("opaque-test"));
                assertFalse(requests.toString().contains("outside"));
                String key = mode.equals("chat") ? "messages" : "input";
                for (int i=1; i<requests.size(); i++) {
                    JSONArray earlier = requests.get(i-1).getJSONArray(key), later = requests.get(i).getJSONArray(key);
                    if (!subscriptionMode) {
                        assertEquals(requests.get(0).getJSONArray("tools").toString(), requests.get(i).getJSONArray("tools").toString());
                        assertEquals(3000, requests.get(i).getInt(responseMode ? "max_output_tokens" : "max_tokens"));
                    } else {
                        assertFalse(requests.get(i).has("max_output_tokens"));
                    }
                    for (int j=0; j<earlier.length(); j++) assertEquals(earlier.get(j).toString(), later.get(j).toString());
                }
                JSONArray last = requests.get(4).getJSONArray(key);
                List<JSONObject> outputs = new ArrayList<>();
                for (int i=0;i<last.length();i++) {
                    JSONObject entry = last.getJSONObject(i);
                    if (entry.optString("role").equals("tool") || entry.optString("type").equals("function_call_output"))
                        outputs.add(entry);
                }
                assertEquals(4, outputs.size());
                String outputKey = mode.equals("chat") ? "content" : "output";
                String idKey = mode.equals("chat") ? "tool_call_id" : "call_id";
                for (int i=0;i<4;i++) assertEquals("step_" + i, outputs.get(i).getString(idKey));
                assertFalse(new JSONObject(outputs.get(0).getString(outputKey)).getBoolean("ok"));
                assertEquals("one", new JSONArray(outputs.get(1).getString(outputKey)).getJSONObject(0).getString("uid"));
                var extra = new JSONObject(outputs.get(2).getString(outputKey));
                assertEquals(1, extra.getInt("already_read"));
                assertEquals("two", extra.getJSONArray("items").getJSONObject(0).getString("uid"));
                assertFalse(new JSONObject(outputs.get(3).getString(outputKey)).getBoolean("ok"));
                Map<?, ?> metrics = (Map<?, ?>) result.get("agent_metrics");
                List<?> calls = (List<?>) metrics.get("calls");
                assertEquals(5, calls.size());
                assertNull(((Map<?, ?>) calls.get(1)).get("usage"));
                if (!mode.equals("chat")) {
                    assertEquals(0L, ((Map<?, ?>) ((Map<?, ?>) calls.get(0)).get("usage")).get("cachedInputTokens"));
                    assertTrue(requests.get(1).toString().contains("opaque-test"));
                } else {
                    assertNull(((Map<?, ?>) calls.get(0)).get("usage"));
                }
                assertEquals(mode.equals("chat") ? "https://assistant.test/v1/chat/completions" :
                    subscriptionMode ? "https://api.openai.com/v1/responses" : "https://assistant.test/v1/responses", endpoints.get(0));
            } finally {
                explicitProtocol = false;
                responseMode = false;
                subscriptionMode = false;
            }
        }
    }

    @Test
    public void stoppedAgentDoesNotSendNextModelCall() throws Exception {
        responseMode = false;
        subscriptionMode = false;
        explicitProtocol = false;
        // After the model's first HTTP response has actually returned, the
        // foreground transport guard sees cancellation before any tool read
        // and before any second model request.
        responses.clear();
        requests.clear();
        responses.add(message(call("calendar_step", "query", agentQuery("2027-01-01", "2027-01-01"))));
        Method method = LocalAssistant.class.getDeclaredMethod("callModelWithProgress", String.class, List.class,
            JSONArray.class, JSONObject.class, String.class, kotlin.jvm.functions.Function2.class);
        method.setAccessible(true);
        kotlin.jvm.functions.Function2<String, Integer, kotlin.Unit> callback = (phase, step) -> {
            if (phase.equals("validating")) throw new IllegalStateException("已停止等待本轮助手。");
            return kotlin.Unit.INSTANCE;
        };
        var failure = assertThrows(InvocationTargetException.class, () -> method.invoke(assistant,
            "查询日程", List.of(), new JSONArray(), new JSONObject(), "test-key", callback));
        assertTrue(failure.getCause() instanceof IllegalStateException);
        assertEquals(1, requests.size());
        assertTrue(responses.isEmpty());
    }

    @Test
    public void invalidMultipleCallsAreNotAppendedOrExecuted() throws Exception {
        responseMode = false;
        subscriptionMode = false;
        explicitProtocol = false;
        responses.clear();
        responses.add(new JSONObject().put("tool_calls", new JSONArray()
            .put(call("calendar_step", "a", agentQuery("2027-01-01", "2027-01-01")))
            .put(call("delete_everything", "b", new JSONObject()))));
        responses.add(new JSONObject().put("content", "请确认具体日期。"));
        var result = agentRun(new ArrayList<>(), List.of());
        assertTrue(((List<?>) result.get("editable")).isEmpty());
        assertEquals(2, requests.size());
        assertFalse(requests.get(1).toString().contains("delete_everything"));
        assertTrue(requests.get(1).toString().contains("应用工具反馈"));
    }

    @Test
    public void customProtocolSwitchDoesNotReuseKeyAtNewOrigin() throws Exception {
        Map<String, String> values = new java.util.HashMap<>(Map.of(
            "provider", "custom", "base", "https://assistant.test/v1", "key", "opaque-fixture-key",
            "model", "example", "protocol", "chat_completions"));
        SharedPreferences prefs = (SharedPreferences) Proxy.newProxyInstance(
            SharedPreferences.class.getClassLoader(), new Class<?>[]{SharedPreferences.class},
            (proxy, method, args) -> {
                if (method.getName().equals("getString")) return values.getOrDefault(args[0], (String) args[1]);
                if (method.getName().equals("edit")) {
                    return Proxy.newProxyInstance(SharedPreferences.Editor.class.getClassLoader(),
                        new Class<?>[]{SharedPreferences.Editor.class},
                        (editor, action, pair) -> {
                            if (action.getName().equals("putString")) {
                                values.put((String) pair[0], (String) pair[1]); return editor;
                            }
                            if (action.getName().equals("commit")) return true;
                            throw new AssertionError(action.getName());
                        });
                }
                throw new AssertionError(method.getName());
            });
        LocalAssistant local = new LocalAssistant(prefs, null);
        var result = local.request("provider_set", Map.of("provider", "custom",
            "baseUrl", "https://assistant.test/v1", "model", "example", "apiKey", "", "protocol", "responses"));
        assertEquals("responses", result.get("protocol"));
        assertEquals("opaque-fixture-key", values.get("key"));
        assertFalse(result.toString().contains("opaque-fixture-key"));
        for (String endpoint : List.of("https://other.test/v1", "https://assistant.test:9443/v1", "http://assistant.test/v1")) {
            assertThrows(IllegalArgumentException.class, () -> local.request("provider_set",
                Map.of("provider", "custom", "baseUrl", endpoint, "model", "example", "apiKey", "", "protocol", "responses")));
            assertEquals("https://assistant.test/v1", values.get("base"));
        }
    }

    private static JSONObject responseFunction(String name, String id, JSONObject args) throws JSONException {
        return new JSONObject().put("status", "completed").put("output", new JSONArray().put(
            new JSONObject().put("type", "function_call").put("name", name)
                .put("call_id", id).put("arguments", args.toString())));
    }

    @Test
    public void onlyRemembersClearUserFacts() throws Exception {
        Object preference = automaticMemory.invoke(assistant, "你好。我平时喜欢下午开会。");
        assertEquals("偏好", preference.getClass().getMethod("getFirst").invoke(preference));
        assertEquals("下午开会", preference.getClass().getMethod("getSecond").invoke(preference));
        assertNull(automaticMemory.invoke(assistant, "我喜欢下午开会吗？"));
        assertNull(automaticMemory.invoke(assistant, "我喜欢提醒我开会"));
    }

    @Test
    public void allDayQueryUsesHalfOpenDatesAndIncludesAnOngoingHoliday() throws Exception {
        responseMode = false;
        subscriptionMode = false;
        responses.clear();
        List<?> items = List.of(
            Map.of("uid", "e1", "title", "跨年", "type", "event", "all_day", true,
                "start", "2026-12-31", "end", "2027-01-03"),
            Map.of("uid", "e2", "title", "已结束", "type", "event", "all_day", true,
                "start", "2026-12-31", "end", "2027-01-01"),
            Map.of("uid", "e3", "title", "次日", "type", "event", "all_day", true,
                "start", "2027-01-02", "end", "2027-01-03"));
        responses.add(message(call("list_items", "dates", new JSONObject()
            .put("first", "2027-01-01").put("last", "2027-01-01"))));
        JSONObject edit = new JSONObject().put("action", "move").put("uid", "e1")
            .put("loc", "南楼").put("source", "跨年地点改成南楼");
        responses.add(message(call("preview_changes", "preview", new JSONObject()
            .put("notes", "请核对").put("changes", new JSONArray().put(edit)))));
        var result = run("元旦当天的跨年地点改成南楼", items, new JSONArray());
        assertEquals(List.of(0), result.get("editable"));
        var row = (Map<?, ?>) ((List<?>) result.get("rows")).get(0);
        var after = (Map<?, ?>) row.get("after");
        assertEquals("2026-12-31", after.get("start"));
        assertEquals("2027-01-03", after.get("end"));
        assertEquals(true, after.get("all_day"));
        assertEquals("南楼", after.get("loc"));
        JSONArray messages = requests.get(1).getJSONArray("messages");
        JSONArray matches = new JSONArray(messages.getJSONObject(messages.length() - 2).getString("content"));
        assertEquals(1, matches.length());
        assertEquals("e1", matches.getJSONObject(0).getString("uid"));
        var properties = requests.get(1).getJSONArray("tools").getJSONObject(0)
            .getJSONObject("function").getJSONObject("parameters").getJSONObject("properties")
            .getJSONObject("changes").getJSONObject("items").getJSONObject("properties");
        assertEquals("boolean", properties.getJSONObject("all_day").getString("type"));
    }

    @Test
    public void workspaceUsesOneIsolatedToolOnAllThreeTransports() throws Exception {
        Method exchange = LocalAssistant.class.getDeclaredMethod("workspaceCall",
            JSONArray.class, JSONObject.class, String.class);
        exchange.setAccessible(true);
        // A new in-memory preference store for this test only. No device or real API key.
        String[] data = {new JSONObject().put("facts", new JSONObject().put("memo", "local-only")).toString()};
        ClassLoader loader = getClass().getClassLoader();
        var editor = Proxy.newProxyInstance(loader, new Class<?>[]{SharedPreferences.Editor.class},
            (proxy, method, args) -> {
                if (method.getName().equals("putString")) { data[0] = (String) args[1]; return proxy; }
                if (method.getName().equals("commit")) return true;
                throw new AssertionError(method.getName());
            });
        var prefs = (SharedPreferences) Proxy.newProxyInstance(loader, new Class<?>[]{SharedPreferences.class},
            (proxy, method, args) -> method.getName().equals("edit") ? editor
                : args[0].equals("data") ? data[0] : args[1]);
        var protocol = new WorkspaceProtocol(prefs);
        var request = Map.of("thread", "默认", "version", 0, "today", "2026-12-31",
            "text", "请新建倒数日「展评」，日期为明天");
        JSONObject args = new JSONObject().put("entity", "countdown").put("action", "create")
            .put("target", "").put("title", "展评").put("detail", "").put("date", "2027-01-01").put("project", "");
        try {
            for (int mode = 0; mode < 3; mode++) {
                responseMode = mode == 1;
                subscriptionMode = mode == 2;
                requests.clear();
                responses.clear();
                responses.add(mode == 0 ? message(call("preview_workspace", "one", args))
                    : responseFunction("preview_workspace", "one", args));
                var output = protocol.proposal(request, (messages, tool) -> {
                    try {
                        return (JSONObject) exchange.invoke(assistant, messages, tool, "test-key");
                    } catch (ReflectiveOperationException error) { throw new AssertionError(error); }
                });
                assertNull(output.get("previous"));
                assertEquals("2027-01-01", ((Map<?, ?>) output.get("proposal")).get("date"));
                assertEquals(1, requests.size());
                assertTrue(responses.isEmpty());
                JSONObject payload = requests.get(0);
                assertFalse(payload.toString().contains("local-only"));
                assertFalse(payload.toString().contains("list_items"));
                assertFalse(payload.toString().contains("preview_changes"));
                JSONArray input = payload.getJSONArray(mode == 0 ? "messages" : "input");
                assertEquals(2, input.length());
                JSONObject user = new JSONObject(input.getJSONObject(1).getString("content"));
                assertEquals(3, user.length());
                assertEquals(request.get("text"), user.getString("request"));
                assertEquals(request.get("today"), user.getString("today"));
                assertEquals(0, user.getJSONArray("recent").length());
                if (mode != 0) assertFalse(payload.getBoolean("store"));
                if (subscriptionMode) {
                    assertTrue(payload.getBoolean("stream"));
                    assertEquals("additional_tools", input.getJSONObject(0).getString("type"));
                    assertFalse(payload.has("tools"));
                } else assertEquals("required", payload.getString("tool_choice"));
                JSONArray tools = (subscriptionMode ? input.getJSONObject(0) : payload).getJSONArray("tools");
                assertEquals(1, tools.length());
                JSONObject fn = tools.getJSONObject(0);
                if (mode == 0) fn = fn.getJSONObject("function");
                assertEquals("preview_workspace", fn.getString("name"));
                assertFalse(fn.getJSONObject("parameters").getBoolean("additionalProperties"));
                assertEquals(7, fn.getJSONObject("parameters").getJSONArray("required").length());
                assertFalse(data[0].contains("展评"));
            }
        } finally {
            subscriptionMode = false;
            responseMode = false;
            responses.clear();
        }
    }

    @Test
    public void calendarTurnsExcludeLocalWorkspaceReceipts() throws Exception {
        subscriptionMode = false;
        responseMode = false;
        responses.clear();
        JSONArray history = new JSONArray()
            .put(new JSONObject().put("role", "user").put("text", "regular-dialog"))
            .put(new JSONObject().put("role", "user").put("text", "private-action").put("workspace", true))
            .put(new JSONObject().put("role", "assistant").put("text", "private-receipt").put("workspace", true));
        responses.add(new JSONObject().put("content", "你好"));
        run("你好", List.of(), history);
        assertEquals(1, requests.size());
        String sent = requests.get(0).toString();
        assertTrue(sent.contains("regular-dialog"));
        assertFalse(sent.contains("private-"));
        assertFalse(sent.contains("preview_workspace"));
    }
}
