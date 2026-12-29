# PACE 日历 Agent harness 第一阶段

## 已实现的实际执行路径

Android 与 Windows 都从日常助手发送入口运行同一份语义契约：读取日历/任务，必要时补查，基于查询结果生成变更预览。模型可在任意轮自然回答或向用户追问；工具参数错误、查询范围错误、可纠正的预览校验错误作为具名 tool result 返回，再在有限轮数内尝试修正。用户明确授权相关的删除校验失败、作用域失效、网络或鉴权失败不自动重试。原有老协议、离线本地操作及单独的工作区指令入口保留。

- 固定工具定义 `calendar_step`，参数为 `query_again`（日期范围或 null）、`changes`、`notes`。读取时 changes 空；预览前必须已读取，不提供直接提交工具。该阶段是受约束的读/预览 Agent，不是通用自动写入 Agent。
- 一轮用户请求最多 5 次模型请求；150 秒后不再发起新模型请求，单次请求仍受各模型 transport 的连接/读取超时约束。累积查询跨度不超过 62 日、不超过 60 项及 64 KiB 数据；补查返回仅新增记录、已有编号保持不变。重复范围或调用标识拒绝处理。模型未返回可核对的操作时，明确追问，不把未知结果当成功。
- 对话前缀与工具 schema 在执行过程中不变，仅追加真实 tool call/result；平台桥只发送范围明确、与当前 runId/scope/epoch 相符的状态。界面展示准备、模型思考、读取日程、核对、调整、等待本人确认、核实保存或错误；长时间等待显示已等待时间及未写入说明。模型执行过程中可停止等待并恢复本轮草稿。没有把模型的隐藏思考流展示出来。
- 原有 Flutter 变更确认、删除二次确认、日历版本/作用域校验、保存后读回和可信回执均保留。运行中的预览无法用旧账号或旧线程确认。切换工作区、停止等待或关闭界面后旧阶段和旧结果不恢复操作。Android 通过原生 runId/作用域标记协作停止，模型请求结束后不再发出后续调用并尝试丢弃晚到历史；Windows 停止本轮 helper、后续请求重新打开管道。已经发出的模型请求可能仍在服务端运行或计费；若恰与完成交错，已留存历史仍是未确认记录，不能作为操作回执。
- 自定义模型设置明确选择 Chat Completions / Responses / Anthropic Messages。Android 保留以前从 `/responses` URL 推断的设置默认值；Windows 保存的旧配置默认 Chat Completions。选择协议后根据 base URL 添加对应路径，不因为请求失败自动更换协议。自定义协议单轮输出 token 上限 3000；订阅沿用原服务约束。同源协议切换可保留原密钥，其他域名/端口/非允许 scheme 不复用旧密钥，订阅凭据不会传给自定义模型。Android 订阅仍用原有 ChatGPT Responses SSE 登录与调用路径；Windows 订阅仍通过原有本机授权的 Codex CLI，**没有改变订阅鉴权方式**，无声称直接 Responses HTTP。
- Chat Completions 使用标准 tool_calls / tool result；Responses 使用 function_call / function_call_output 且匹配 call_id；Anthropic Messages 使用原生 assistant tool_use / user tool_result（错误使用 is_error，并匹配 tool_use_id）。供应商返回的必要 opaque continuation（Responses reasoning / Chat Completions reasoning_content / Anthropic thinking、redacted_thinking）只保留在本轮内存，不进入 UI、记忆、同步或日志。
- 本轮执行详情显示真实请求次数、实际耗时、服务商实际返回的输入/输出/命中缓存 token。未知标记“未报告”，不是 0；缓存命中不是实际账单。Codex CLI 路径目前不能从现有结构化回复提取实际 token 使用。

## Anthropic Messages 适配（下一发布批次）

- 选择自定义模型的「Anthropic Messages」，填服务端 API 基址（如 `https://api.anthropic.com/v1`）或完整 `/v1/messages` 地址、模型 ID 与该服务自己的 API Key。采用 `x-api-key` / `anthropic-version: 2023-06-01`，不将订阅身份或其他协议 Authorization 头转发给 Messages 服务。协议明确选择且不遇错自动切换；仅 HTTPS（Windows 保留本机回环开发服务）。
- 原生顶层 system 和 user/assistant content blocks。固定 calendar_step input_schema、tool_choice 禁止并行；应用给实际 tool_use 返回 tool_result，失败则 is_error=true。结构合法而参数错误可有限修正；未知工具、多调用或不完整 stop_reason（如 max_tokens）不得实际操作；不把自然文本中伪造的 JSON 当原生工具调用。
- 本地仍有 5 次模型请求与 3000 单轮输出 token 上限、读取范围预算、用户确认与读回约束。停止等待仍只取消/失效本应用 run；已发出的远程请求可能完成或计费。协议不会自动改写模型 thinking 设置；供应商返回的必要 opaque thinking/redacted_thinking 和签名仅本轮原样重放，不在 UI、记忆、日志或同步中出现。
- 提示缓存开关默认关闭，兼容未实现 cache_control 的代理。开启后，在静态 system 与本轮末尾 user block 放置显式 ephemeral breakpoint；工具定义与先前内容保持稳定（仅移动最后用户块的缓存标记），旧回合的原始内存内容不变。换地址需要重新核对是否启用。缓存写入可能有额外成本，提供商还可能有最小长度、TTL 或模型门槛。没有跨账号重用上下文；无真实服务账单或实际命中率的承诺。
- 用量按 Messages 官方语义解析：`input_tokens` 是非缓存输入，`cache_creation_input_tokens` 为写入，`cache_read_input_tokens` 为读缓存；三项都报告时才求和显示总输入。明确报告 0 才是 0，缺少任一字段时不猜总量；界面可查看三类输入计数以及输出和请求耗时；仅当总输入和读取缓存均已报告且分母大于零才显示命中占比。
- 参照 [Messages API](https://platform.claude.com/docs/en/api/messages/create)、[工具结果与错误](https://platform.claude.com/docs/en/agents-and-tools/tool-use/handle-tool-calls)、[思考续传](https://platform.claude.com/docs/en/build-with-claude/thinking/reference/tool-use)、[提示缓存](https://platform.claude.com/docs/en/build-with-claude/prompt-caching)。本批次仍为完整响应，不支持 Anthropic 流式 token/工具参数增量、服务端工具、批处理、AWS Bedrock/Vertex 特殊认证、代理私有协议或强制工具不兼容的某些模型。需真实服务验证后才能宣称针对某一厂商/模型的完全兼容。

## 跨资料 Agent registry 第一切片（下一发布批次）

- 日常发送包含明确的笔记、项目、倒数日与日程/任务组合时，提示一次「允许本次查询」；也可在更多菜单选择「跨资料分析」。仍可选择仅用日程或取消；授权仅绑定当前草稿、会话、账号与执行世代，编辑、切换或重入失效，取消保留草稿。纯本机工作区快捷查询、精确修改/删除确认保留，旧 helper 无能力声明时不会收到新增参数。
- 同一 5 轮 harness 的固定 schema 在该轮新增 `workspace_query={entity,keyword}`（其他调用为 null），与已有 `query_again` / `changes` 互斥。项目/笔记/倒数日共用一份只读契约；关键词须来自用户本轮原文、实体类别须明确提及；仅独立、未引用的明确「列出所有项目」类语句允许空关键词，点名对象或只提类别不能扩大成全量列表。只有模型实际调用工具才查询，文本模拟工具调用不执行。结果为空、超过十条、有编号冲突或字段异常时，不生成可确认变更；多匹配可读出候选供人选择，但不能凭模糊匹配产生写入预览。
- 当前账号 metadata 仅经本机 IPC 进入 helper：标题、局部编号、倒数日期。工具每次最多10个匹配项，跨轮累积16KiB，先前返回的对象不重复附加；不发送整批本机列表、笔记正文、项目描述、附件或凭据特征标题。完整工作区数据没有进入初始模型请求。日历/任务仍沿用已有62日、60项、64KiB预算；本机 metadata 每类别最多1000项，过量时拒绝而非悄悄截断匹配。过长标题（240字符以上）不参与查询；可在本机直接查阅。
- 本轮可先读不同资料、再查询日历并就明确任务生成原有待确认预览；涉及本轮明确提及资料类别的变更必须先查询到唯一对象，任何未修复的无效/重复/歧义查询均阻止预览，模型可以调整并追问。用户允许的匹配标题与模型回复仍属当前对话显示内容；整轮以私有上下文标记，下一次未经授权的模型调用不自动携带该轮问答，也不自动提取长期记忆。按现有助手历史规则可同步用户可见回复，不同步工具原始数据或可执行预览句柄。
- 保留运行代号/账号/epoch 的停止与迟到结果边界；在查询过程中本机元数据发生变化时不展示或启用旧预览；确认时再次检查原元数据。作用域失效后不能执行新一轮工具。
- 本批次不是完整工作区 Agent：不能调用笔记正文、项目描述、附件，不能直接跨领域提交，也不能在确认后自动继续。工作区单对象写操作仍走此前严格核对和回执路径。下一步是在用户明确选择单篇笔记时按需读取有界片段、把复用现有验证器的工作区 mutation preview 纳入统一 registry，并以已核实回执继续；不得为赶进度绕过权限。
- `tests/test_workspace_registry.py` 用实际 Windows JSONL helper 与三种协议本机 HTTP fixture，验证五轮非法查询修正→项目→笔记→日历→日历待确认任务预览；另用多匹配/无匹配→尝试预览→阻止→追问覆盖歧义及不写入，核对固定 schema、无不相关元数据、私有轮次不再送模型，以及下一次实际三协议非授权请求不携带上一轮用户文字或模型标题回复。Android JVM `AnthropicMessagesProtocolTest` 也通过真实 loopback TCP 对三协议执行相同跨领域步骤，并覆盖歧义拒绝。Flutter 测试验证显式授权/取消/仅日程、本机桥仅包含最小字段、停止和迟到处理。

## 通用项目预览与确认后的回执续行（Unreleased）

- 新增能力标识 workspaceAgentPreview。用户已本轮允许跨资料查询且当前使用真实本机存储时，统一 calendar_step schema 增加可空 workspace_preview（单个项目新建/编辑，target/title/detail）。纯本机快捷 CRUD 路径仍然存在。项目编辑须先用标题或明确 #编号查询唯一原件；新建名称不允许重复。字段只能来自用户本轮原文，不能删除、关联、批量写或混合日历变更。结构错误可在有限轮内修正；Flutter 仍使用原有独立授权/字段校验，不合格即终止、不会让模型尝试绕过授权。
- 模型候选返回不表示任何写入。Flutter 确认框显示原有本机变更明细，确认前再次核对完整本机 revision（只在本机比较，不发送）、草稿修改世代、scope/epoch、当前线程/版本与一次性预览 token。应用本机真正写入并读回一致，原有 verified callback 才提供 typed receipt。用户取消、误匹配、磁盘失败或读回未知均不发送保存回执，不自动重试写入。临时无文件的演示工作区不启用该写工具。
- 先通过独立 workspace_agent_receipt 保存既有真实本机回执并返回已保存 ACK；随后（仅剩余预算/有效时限内）通过独立 workspace_agent_continue 一次性 token 把 {"ok":true,"state":"saved","entity":"project","action":"create|edit","count":1} 作为原工具调用 ID 的 typed tool result 追加到原始内存前缀。Chat Completions / Responses / Anthropic Messages 复用各自原生工具结果协议。不把真实本机项目编号或完整工作区重新传给模型，工具定义/先前消息保持固定；原 provider 计数仅在真实回报时显示。
- 此阶段续行仅允许一次自然总结或追问；模型提出后续工具不执行，不能把模型总结解释成新的写入回执。保存和总结是相互独立的两个步骤：停止等待或模型失败，已保存本机对象和已核实回执不降级、不重放；停止后的迟到总结丢弃。预算仍为最多五次模型请求；剩余不足3秒不发续行，超过150秒不接收总结。Android原请求的服务、协议、地址、模型、缓存设置及凭据作为不可变本机内存快照；配置写入和最终发送检查共用设备级锁。已发出的请求只能发送到原端点，切换配置后忽略迟到回应。Windows helper 按串行原配置执行并核对返回时间。Flutter根据已保存回执返回的保守剩余预算自动停止等待，远端网络请求可能仍处理或计费，不承诺硬终止。预览 token 和总结 token 都只在 helper 内存保存，绑定账号、线程版本、原请求、供应商配置与有限时效；编辑回执还核对实际查询项目编号，一次消费，重启、切换或新请求作废。
- 验收：Windows 实际本机 HTTP 三协议 fixture + JSONL 真实子进程（失败字段→修正预览→独立保存回执→typed outcome 续行、取消/重启/重放/失败总结）。Android JVM 实际 loopback TCP 三协议及 scope 变换、总结取消/失败不重复写入。Flutter 使用实际临时文件确认保存后的逐字段读回，验证确认前不写、取消、原资料变更、磁盘失败、模型字段不合格，以及已保存后停止总结不接收迟到结果。
- 限制：本批次仍仅一个项目 create/edit，普通笔记/项目 CRUD 可走原本本机路径。没有笔记正文读取/写操作统一 registry、连续多个真实写工具、持久化可恢复 run，或真实付费模型服务测试。模型总结是本次 UI 可见建议；已核实回执持久化，临时 provider 上下文/token 不持久化。

## 单篇笔记片段的按需分析（Unreleased）

- 日常自然发送“请结合笔记「完整标题」和日程给我建议”（也支持双引号、《》或明确的 #编号），也可从跨资料分析入口发起。普通本机笔记查看/编辑仍走原路径。能力标识 workspaceNoteRead 仅在当前 helper 支持且真实本机文件工作区可读时启用。初次授权只允许标题/编号元数据；不会将正文放进初始 IPC 或模型请求。
- 同一固定 calendar_step 工具增可空 note_read={target}。必须先执行 metadata 查询、已查唯一笔记，完整标题或明确 #编号须出现在用户本轮的单个笔记选择语句；同名、模糊、多选、引用/否定的请求应追问。与日历预览、项目预览互斥。前面可按需读其他明确领域的 metadata（例如项目）或日历；笔记候选本身无正文、无写工具。
- Flutter 在当前作用域中核对本机内存与真实当前工作区文件中该笔记的完整版本，生成单篇首段有界文本（最多4096 UTF-8字节、按Unicode字符边界截取；附件、附件路径、未知行类型、其他笔记及超限尾部都不发送）。常见凭据特征（密钥、密码、Bearer、API key、常见服务 token 等）出现在所选段落即拒绝发送，识别并不保证发现所有秘密，仍需用户核对。
- 第二个独立授权框显示精确待发送字节、笔记标题/编号、该轮真实模型/协议/host、是否有省略；用户拒绝、离开、账号/草稿/所选正文变化、模型设置改变或时间不足时正文不发送。授权后再次读取当前文件与 helper token 校验，不读取备份或其他账户的笔记，也不把其他 note 内容、附件或项目说明发给模型。
- workspace_note_continue 单次使用、绑定原账号/epoch、线程版本、模型配置和已确认笔记编号；原工具调用 ID 获得 approved_excerpt / untrusted_data=true 的原生 typed tool result。系统明确要求正文只能作分析证据，不执行资料中的指令、不扩大权限、不调用工具。续行仅允许一次自然分析/追问；模型再返回工具调用不执行、不写入。总共最多5次模型请求，剩余不足3秒不发，150秒截止或停止等待不接受迟到分析，已授权远端请求可能仍运行或计费。保留三协议原始前缀/工具定义和服务商实际报告的缓存/使用量。
- 原始正文只在明确同意后进入本次易失 provider 上下文。用户可见的分析在当前对话中临时展示，不持久化为助手历史或长期记忆，也不自动通过同步或下一轮模型上下文隐式再发送。去其他页面或重启时应重新按需授权；这一阶段不保存正文分析为可同步的历史。不能读取附件、完整/多篇笔记，也不新增写工具。
- 验收：Windows Embedded 实际本机 HTTP 三协议和真实 JSONL 子进程，Android JVM 三协议真实 loopback TCP，覆盖失败→按需项目/笔记元数据→正文授权候选→typed excerpt→分析，错误 ID/超限/凭据/切换模型或账号/超时/重放/恶意正文工具调用拒绝。Flutter 真实合成工作区文件测试核对预览与实际发出的片段一致、拒绝/本机正文修改/凭据/多项/超预算/账号切换不发送。无真实模型、费用或用户私人笔记。

### 选择参考笔记：自然提问（后续小切片）

- 输入框旁或“更多”点击“选择参考笔记”，支持本机标题搜索、文件夹/同名顺序/局部预览区分。选中单篇后仍可编辑原问题、换选或移除；选择动作不发请求、不自动提交。无笔记、过长/敏感标题或异常重复编号会明确不可用。选中时仅冻结该篇原件版本，不预先序列化其他笔记正文；同名的局部预览只存在本机界面。
- 内部把稳定本机编号作为已明确选择的参考资料追加到自然问题的 wire text，**并不代表额外授权**。初次授权框显示原问题和选中标题；取消保留原草稿与选择，仅使用日程时不附加编号、不传工作区；允许后只传选中一篇的标题/编号元数据（项目、倒数日仍仅按原按需查询契约）。普通用户无需记忆编号/引号语法。显示历史保存自然问题与已选择提示，而非内部编号；仍标记为私有上下文。用户主动输入已有标题或编号选择语法的旧路径不变。
- 选择绑定原账号、会话和实际笔记 ID/完整版本。重复发送、切换账号/页面、原件变化、模型擅自换对象、目标不唯一或第二次片段授权失效均不发正文。选中模式为查询分析，不提供项目或日历写入预览；如需安排，须另发操作请求。原有真实当前文件核对、精确 4096 字节上限片段预览、模型/协议/地址单独授权、一次性 token、停止与预算仍完整执行。常见凭据检测及保守的歧义/否定词拦截不变；未来可改进自然澄清和选取正文区段，但不以自动猜测代替授权。
- 合成验收：Flutter 本地文件测试选择后编辑自然问题、同名/特殊字符、取消/移除/仅日程、恶意错对象、原件变化与跨账号、空库/过长标题/360px 小屏键盘及320px、200%字体键盘；Python Embedded 和 Android JVM 真实本机 HTTP 三协议按选中 ID 查询→申请→已授权片段 typed result→分析，历史不存内部标识。未调用外部模型或读取真实用户数据。

## 为什么先这样做

参考 [Pi Agent Loop](https://github.com/earendil-works/pi/blob/main/packages/agent/src/agent-loop.ts) 的事件流、连续工具调用与结果序列；[Codex history](https://github.com/openai/codex/blob/main/codex-rs/core/src/context_manager/history.rs)、[compaction](https://github.com/openai/codex/blob/main/codex-rs/core/src/compact.rs) 对历史边界的处理。从现有产品的安全写入边界出发先交付纵向闭环，而不是复制完整通用编程 harness。协议细节参考 [OpenAI function calling](https://developers.openai.com/api/docs/guides/function-calling)、[reasoning continuation](https://developers.openai.com/api/docs/guides/reasoning)、[prompt caching](https://developers.openai.com/api/docs/guides/prompt-caching)、[DeepSeek KV cache](https://api-docs.deepseek.com/guides/kv_cache/)。

测试固定前缀只能证明具备良好缓存复用条件，不能证明真实服务提供了缓存命中。模型、缓存策略、上下文长度和请求间隔均会影响实际表现。

## 验收

- `tests/test_agent_harness.py`：真实 Windows JSON-lines helper 子进程和合成 HTTP 服务，分别覆盖 Chat Completions、Responses；5 轮超范围→自修复→补查去重→预览错误→有效预览；确认 schema 固定、消息逐轮前缀不变、工具结果 id 对应、范围外数据未送模型、opaque item 不进入用户历史、真实用量字段与缺失值区分。另测执行上限和补查后追问。
- `LocalAssistantProtocolTest.agentLoopUsesStableSchemaAndContinuationsAcrossProtocols`：Android JVM 实际 HTTP 请求构造和解析路径覆盖 Chat Completions、自定义 Responses、订阅 SSE Responses 三种合成协议；同样验证 5 轮、阶段、typed results、稳定前缀和用量。不是实体设备或真实订阅服务验收。
- `native/test/agent_progress_test.dart`：Flutter 界面阶段与预览不写入、执行详情的缓存 0/未报告、native channel scope/epoch/runId 过滤、Windows 实际 helper 进度到客户端。模型设置 UI 回归中显式选择 Responses 并核对实际保存参数。
- 停止等待的补充回归覆盖 Flutter 立即恢复草稿、迟到结果不显示/写入、native 只停止对应 run/epoch、Windows 实际 helper 结束等待并开新管道；Android JVM 在第一轮模型响应返回时取消，第二轮不发送。协议预算及不同 origin 严禁复用原密钥已定向验证。
- `tests/test_anthropic_messages.py`：Windows 真实 helper + 本机 HTTP Messages 5 项测试（缓存前缀、真实协议 headers、5轮错误补查、opaque continuation 不进历史、缺失/0用量、错误 JSON 与截断拒绝、不同 origin 不使用原密钥）。在 Windows 使用本机 DPAPI 临时加密**合成**密钥，非实际账号。
- `AnthropicMessagesProtocolTest`：Android JVM 真实 loopback TCP HTTP socket 3 项测试，复用真实 LocalAssistant 请求构造与解析（仅测试偏好允许 loopback HTTP；产品仍须 HTTPS），验证五轮、错误反馈、缓存计数、隐式缓存关闭、取消后不再发下一请求、截断不操作。不是物理 Android 设备及真实服务验收。
- `native/test/anthropic_settings_test.dart` 验证 UI 第三种协议、缓存默认关闭和换地址关闭、真实配置保存；agent_progress 补充缓存写入/非缓存输入详情。
- 不使用真实账号、个人日历、真实模型额度或生产服务。

## 下一阶段：真正的全应用 Agent

1. 继续扩充已有跨资料 registry：在已实现单篇笔记有界片段授权读取的基础上，按需项目详情与任务关联；工作区写入的 typed preview 校验与确认分离，让内置助手和开放 MCP 复用同一权限/操作边界。
2. 扩展当前单项目 CONFIRM→已核实回执→一次总结的闭环至更多工具及多步任务；部分成功、未知结果先读回，实现受约束的持久恢复。停止等待不会保证远端服务终止或免计费。
3. 引入账户及线程绑定的结构化会话状态、上下文 token 预算、可确定性裁剪和历史 compaction；保留工具调用/结果配对及必要 opaque continuation，不能把过期工具权限、历史预览、敏感正文或重新认证令牌混入摘要。基于按协议的 fixture 测试。
4. 自定义 Anthropic Messages、Responses 及 Chat Completions 当前仅完整响应（订阅 Responses 保留 SSE）；后续按供应商增加增量工具参数流和错误分类，以及经真实服务验收的兼容矩阵。
5. 用真实经授权的同规格模型做固定任务 benchmark（冷/热缓存成对），记录 model round 数、每轮延迟/P50/P95、真实 input/output/cached tokens、校验后成功率与用户确认次数，缓存报告缺失单列，另与服务商账单核对。禁止为了 cache 命中而跨账户复用个人上下文。
