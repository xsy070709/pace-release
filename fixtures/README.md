# `.ics` 导入样例

这些文件使用虚构数据，测试解析器边界，不规定产品的重复导入、冲突处理或同步策略。

## 文件

- `notice-a.ics` 与 `notice-a.json` 配对，提供项目管理第 2 组的答辩、实验、报告和课程通知。
- `notice-b.ics` 与 `notice-b.json` 配对，提供工程训练乙队的独立样例。两题初始均为 3 条，全部确认后为 4 条。这些样例仅用于合成数据测试。

- `basic-multiple-events.ics` 含一个 UTC 定时事件和一个全天事件。
- `chinese-timezone.ics` 含 `Asia/Shanghai` 时区定义及中文摘要，测试时区本地时间解析。
- `duplicate-uid.ics` 在同一日历中含两个 UID 相同、时间和摘要不同的 VEVENT。
- `invalid-calendar-date.ics` 的 DTSTART/DTEND 使用形状合法但不存在的日期 11 月 31 日。可选负面样例。
- `mixed-valid-invalid.ics` 先包含一条有效事件，随后是一条日期无效的事件，用于验证整批失败时没有部分写入。

## 解析预期

- `basic-multiple-events.ics` 应识别两个 VEVENT。第一个为 2026-11-23 01:00 至 01:30 UTC。第二个为全天事件，DTEND 是排他结束值，覆盖 2026-11-24 这一天。
- `chinese-timezone.ics` 应识别一个事件，TZID 为 `Asia/Shanghai`，本地开始时间 2026-11-23 09:00，结束时间 09:45，摘要保留中文。样例随附的 VTIMEZONE 将该测试时段定义为 UTC+08:00。
- `duplicate-uid.ics` 按源文本应识别两个 VEVENT，二者 UID 相同，各自时间和摘要可区分。面对同一文件内相同 UID 的不同组件时，导入器如何拒绝、合并或保留需要产品规则明确。不要把任一种处理方式当成样例既定预期。
- `invalid-calendar-date.ics` 的日期值无法映射到公历日期，应在解析时识别为无效输入。错误展示、整份文件拒绝还是跳过该事件，属于产品行为，需另行定规则。
- `mixed-valid-invalid.ics` 的首条事件是北京时间 11 月 23 日 10:00–10:30，第二条使用不存在的 11 月 31 日。解析整份文件应报告日期错误，且不返回部分解析的日程。

## 使用边界

这些是解析器输入样例和事实预期，不等同于已确定的日历来源、导入重复策略、冲突解决方式或同步方向。`DTSTAMP` 为固定测试值，不代表真实创建时间。
