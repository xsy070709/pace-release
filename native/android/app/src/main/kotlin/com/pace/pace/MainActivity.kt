package com.pace.pace

import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import android.content.Context
import java.util.concurrent.Executors
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.SynchronousQueue
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean

private val assistantMessages = setOf(
    WorkspaceProtocol.STALE, WorkspaceProtocol.BAD_TOOL, WorkspaceProtocol.BAD_RECEIPT, CalendarAgentLoop.STOPPED,
    "请提供不含凭据的简短工作区指令。", "请核对设备日期。",
    "请选择模型服务", "Android 暂不支持此模型服务", "请输入有效的 API 地址",
    "API 地址需要使用 HTTPS，且不能包含账号、查询参数或片段", "请输入模型名称", "请输入 API 密钥",
    "请选择支持的 API 协议。", "提示缓存配置无效。", AnthropicMessages.INCOMPLETE, "保存模型设置失败", "保存助手数据失败", "输入为空或过长", "请先在助手设置中配置 API 地址、模型和密钥",
    "无法连接模型服务，请检查网络和 API 地址。", "模型请求失败，请检查 API 设置。",
    "模型未返回有效查询范围，请重新描述日期。", "模型未返回有效的日程预览，请重试。",
    "日程预览过多，请分批处理", "助手返回了不支持的日程操作", "原日程不存在，请重新预览",
    "请在本轮明确写出删除指令和事项全名，清空地点或说明请单独操作。",
    "存在同名或重复记录，请在日历核对后手动删除。", "删除对象或字段不一致，请重新核对。",
    "查询范围内找不到唯一原件，请重新预览", "请在日历中核对全天事项", "请使用精确到分钟的 UTC 时间",
    "全天日程请用 YYYY-MM-DD，结束日期不包含当天", "全天只适用于日程，请核对日期和类型",
    "请确认全天日程的起止日期，不要以定时日程替代",
    "字段必须是文本，清空请用空字符串", "请同时提供起止时间", "请重新描述日期及查询范围",
    "只有任务可以设置布尔完成状态",
    "同一事项不能重复修改", "日程标题或类型无效", "日程时间格式无效", "日程时间无效",
    "日程结束时间无效", "原日程类型不匹配", "重要性应为 1 至 5 级", "提醒时间无效",
    "模型返回了多个工具调用，请重试。", "模型返回了无效的工具调用。", "模型返回的工具参数无效，请重试。",
    "模型未查询日程，请重试。", "请将查询范围限制在 62 天内。",
    "订阅正在刷新，请稍后重试。", "订阅模型仍在刷新，请稍后重试。", "订阅授权已变化，请重试。",
    "请先刷新并选择当前 ChatGPT 账号可用的模型。", "ChatGPT 登录不可用", "请选择当前 ChatGPT 账号可用的模型", "模型未完成响应，请重试。",
    "模型响应过长。", "请先使用 ChatGPT 登录。", "无法打开浏览器，请检查手机浏览器。",
    "该账号尚未授权使用 ChatGPT 订阅额度。",
    "助手作用域标识无效。", "当前已是本机默认工作区，无需迁移。",
    "没有可导入的本机旧助手历史。", "当前账号已有助手历史或记忆，为避免覆盖未执行导入。"
)

class MainActivity : FlutterActivity() {
    private val assistantExecutor = Executors.newFixedThreadPool(4)
    // Slow subscription metadata never consumes the device configuration
    // worker; bounded lanes reject overlap rather than accumulating retries.
    private val providerControl = ThreadPoolExecutor(1, 1, 0, TimeUnit.MILLISECONDS, ArrayBlockingQueue(8))
    private val providerRead = ThreadPoolExecutor(1, 1, 0, TimeUnit.MILLISECONDS, SynchronousQueue())
    private data class AgentRun(val scope: String, val epoch: Long, val cancelled: AtomicBoolean = AtomicBoolean())
    private val agentRuns = ConcurrentHashMap<Long, AgentRun>()
    private var attachedAssistant: LocalAssistant? = null
    private var assistantChannel: MethodChannel? = null
    private var attachedEngine: FlutterEngine? = null

    private companion object {
        val assistantLifecycle = AssistantLifecycle()
    }

    private fun detachAssistant() {
        val instance = attachedAssistant ?: return
        agentRuns.values.forEach { it.cancelled.set(true) }
        agentRuns.clear()
        // Both channel registration and removal run on the Android main
        // thread. Never unregister a replacement on a reused messenger.
        val ownsChannel = assistantLifecycle.owns(instance)
        assistantLifecycle.detach(instance)
        if (ownsChannel) assistantChannel?.setMethodCallHandler(null)
        assistantChannel = null
        attachedAssistant = null
        attachedEngine = null
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        if (attachedEngine === flutterEngine) {
            detachAssistant()
        }
        super.cleanUpFlutterEngine(flutterEngine)
    }
    override fun provideFlutterEngine(context: Context): FlutterEngine = PaceWorkspaceEngine.get(context)

    override fun shouldDestroyEngineWithHost(): Boolean = false

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        detachAssistant()
        val assistant = LocalAssistant(applicationContext)
        assistantLifecycle.attach(assistant)
        attachedAssistant = assistant
        attachedEngine = flutterEngine
        assistantChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "pace/assistant")
        assistantChannel?.setMethodCallHandler { call, result ->
            if (!assistantLifecycle.owns(assistant)) {
                result.error("scope", WorkspaceProtocol.STALE, null)
                return@setMethodCallHandler
            }
            if (call.method == "set_scope") {
                try {
                    val scope = requireNotNull(call.argument<String>("scope"))
                    val epoch = requireNotNull(call.argument<Number>("epoch")).toLong()
                    assistant.switchScope(scope, epoch)
                    result.success(true)
                } catch (e: Exception) {
                    val message = e.message
                    result.error("scope", if (message in assistantMessages) message else "助手作用域切换失败。", null)
                }
                return@setMethodCallHandler
            }
            if (call.method == "cancel_agent") {
                val id = call.argument<Number>("runId")?.toLong()
                val scope = call.argument<String>("scope")
                val epoch = call.argument<Number>("epoch")?.toLong()
                val run = id?.let { agentRuns[it] }
                val accepted = run != null && scope == run.scope && epoch == run.epoch &&
                    assistant.isScopeActive(run.scope, run.epoch)
                if (accepted) run.cancelled.set(true)
                result.success(accepted)
                return@setMethodCallHandler
            }
            if (call.method != "request") {
                result.notImplemented()
                return@setMethodCallHandler
            }
            val op = call.argument<String>("op") ?: ""
            val body = call.argument<Map<String, Any?>>("body") ?: emptyMap()
            val scope = call.argument<String>("scope")
            val epoch = call.argument<Number>("epoch")?.toLong()
            if (scope == null || epoch == null || epoch < 0) {
                result.error("scope", "助手作用域标识无效。", null)
                return@setMethodCallHandler
            }
            val runId = call.argument<Number>("runId")?.toLong()
            if (runId != null && (op !in setOf("assistant_preview", "workspace_agent_continue", "workspace_note_continue") || runId <= 0 || runId >= (1L shl 53))) {
                result.error("request", "请求格式无效。", null)
                return@setMethodCallHandler
            }
            val run = runId?.let { AgentRun(scope, epoch) }
            if (runId != null && run != null && agentRuns.putIfAbsent(runId, run) != null) {
                result.error("request", "请求格式无效。", null)
                return@setMethodCallHandler
            }
            val progress: ((String, Int) -> Unit)? = runId?.let { id ->
                { phase, step ->
                    runOnUiThread {
                        if (assistantLifecycle.owns(assistant) && assistant.isScopeActive(scope, epoch) &&
                            run?.cancelled?.get() != true) {
                            assistantChannel?.invokeMethod("agent_progress", mapOf(
                                "runId" to id, "scope" to scope, "epoch" to epoch,
                                "phase" to phase, "step" to step
                            ))
                        }
                    }
                }
            }
            val executor = when {
                op == "provider_models" -> providerRead
                op.startsWith("provider_") -> providerControl
                else -> assistantExecutor
            }
            try {
            executor.execute {
                val response = try {
                    assistant.request(op, body, scope = scope, epoch = epoch, progress = progress,
                        cancelled = { run?.cancelled?.get() == true })
                } catch (e: Exception) {
                    val message = e.message
                    mapOf("error" to (if (message in assistantMessages) message else "助手请求失败，请检查设置后重试。"))
                } finally {
                    if (runId != null && run != null) agentRuns.remove(runId, run)
                }
                runOnUiThread {
                    if (assistantLifecycle.owns(assistant)) {
                        if (assistant.isScopeActive(scope, epoch)) result.success(response)
                        else result.error("scope", WorkspaceProtocol.STALE, null)
                    }
                }
            }
            } catch (_: RejectedExecutionException) {
                if (runId != null && run != null) agentRuns.remove(runId, run)
                result.success(mapOf("error" to "订阅仍在刷新，可切换服务或稍后重试。"))
            }
        }
    }

    override fun onDestroy() {
        detachAssistant()
        assistantExecutor.shutdown()
        providerRead.shutdownNow()
        providerControl.shutdownNow()
        super.onDestroy()
    }
}
