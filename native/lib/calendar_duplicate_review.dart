part of 'main.dart';

extension LocalCalendarDuplicateReview on PaceState {
  CalendarDuplicateReport localDuplicateReport({
    Map<String, String> cachedLabels = const {},
  }) => diagnoseLocalCalendarDuplicates(
    data,
    deviceCalendars,
    cachedCalendarLabels: cachedLabels,
  );

  /// Reuse the workspace scope guard and return only the exact selected
  /// snapshot. No permission request, phone snapshot, save or sync call.
  Future<void> openDuplicateDiagnostics(
    BuildContext sourceContext, {
    Map<String, String> cachedLabels = const {},
  }) async {
    if (!mounted || _writeBlocked) return;
    final scope = activeScope;
    final report = localDuplicateReport(cachedLabels: cachedLabels);
    final selected = await _workspaceDialog<CalendarDuplicateRecord>(
      owner: this,
      context: sourceContext,
      builder:
          (ctx) => _CalendarDuplicateDialog(
            report: report,
            current: () => mounted && sameScope(scope),
          ),
    );
    if (selected == null || !mounted || !sameScope(scope) || _writeBlocked)
      return;
    // A sync may have updated the account while the dialog was visible.
    // Only open the ordinary detail for precisely the reviewed record.
    final matches =
        data.where((r) => r['id'] == selected.snapshot['id']).toList();
    if (matches.length != 1 ||
        !sameSyncValue(matches.single, selected.snapshot)) {
      toast('日程已变化，请重新检查。');
      return;
    }
    detail(matches.single);
  }
}

class _CalendarDuplicateDialog extends StatelessWidget {
  const _CalendarDuplicateDialog({required this.report, required this.current});
  final CalendarDuplicateReport report;
  final bool Function() current;

  List<String> reasons(CalendarDuplicateGroup group) => [
    if (group.clues.contains(CalendarDuplicateClue.savedMirrorMarker))
      '本机保存的关联指向同一个写回标记和日历记录。这只是核对线索，不代表可以删除。',
    if (group.clues.contains(CalendarDuplicateClue.priorWriteback))
      '同一手机日历曾写回并导入相同内容，可能是重新导入，也可能是不同安排。',
    if (group.clues.contains(CalendarDuplicateClue.sameTime) &&
        !group.hasWritebackClue)
      '同名、同时间，不代表是同一日程。',
    if (group.differentSources) '记录来源不同，可能是需要分别保留的安排。',
  ];

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final flattened =
        <({CalendarDuplicateGroup? group, CalendarDuplicateRecord? record})>[
          for (final group in report.groups) ...[
            (group: group, record: null),
            for (final record in group.records) (group: null, record: record),
          ],
        ];
    final height = math.min(480.0, MediaQuery.sizeOf(context).height * .58);
    return AlertDialog(
      title: const Text('检查重复日程'),
      content: SizedBox(
        width: 460,
        height: height,
        child: ListView.builder(
          itemCount: flattened.length + 1,
          itemBuilder: (ctx, index) {
            if (index == 0) {
              return Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      report.groups.isEmpty
                          ? '没有发现需要核对的本机日程。'
                          : '发现 ${report.writebackGroups} 组有写回线索的安排，另有 ${report.sameTimeGroups} 组同名同时间安排。',
                      style: Theme.of(context).textTheme.titleSmall,
                    ),
                    const SizedBox(height: 6),
                    const Text(
                      '仅检查这台设备已保存的日程与上次关联，不访问手机日历。请根据实际安排自行核对，所有原件都会保留。',
                    ),
                    if (report.groups.isEmpty)
                      const Padding(
                        padding: EdgeInsets.only(top: 8),
                        child: Text('其他设备或尚未导入的日历不在这次检查范围内。'),
                      ),
                  ],
                ),
              );
            }
            final item = flattened[index - 1];
            final group = item.group;
            if (group != null) {
              return Container(
                margin: const EdgeInsets.only(top: 12, bottom: 4),
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color:
                      group.hasWritebackClue
                          ? colors.secondaryContainer
                          : colors.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      group.hasWritebackClue
                          ? '可能的重复日程 · ${group.records.where((r) => r.hasWritebackClue).length} 条有线索'
                          : '同名同时间 · ${group.records.length} 条',
                      style: Theme.of(context).textTheme.titleSmall,
                    ),
                    if (group.hasWritebackClue &&
                        group.records.any((r) => !r.hasWritebackClue))
                      Text(
                        '另有 ${group.records.where((r) => !r.hasWritebackClue).length} 条仅同名同时间的安排，作为对照。',
                      ),
                    for (final reason in reasons(group))
                      Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: Text(reason),
                      ),
                  ],
                ),
              );
            }
            final row = item.record!;
            return Card(
              margin: const EdgeInsets.symmetric(vertical: 4),
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      row.title,
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    const SizedBox(height: 4),
                    Text(row.timeLabel),
                    Text(
                      row.hasWritebackClue ? '有写回线索，仍需核对' : '仅同名同时间对照，未发现写回线索',
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                    for (final source in row.sources)
                      Padding(
                        padding: const EdgeInsets.only(top: 3),
                        child: Text(
                          '来源：$source',
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ),
                    if (row.snapshot['loc'] is String &&
                        row.snapshot['loc'] != '')
                      Text('地点：${row.snapshot['loc']}'),
                    if (row.snapshot['remark'] is String &&
                        row.snapshot['remark'] != '')
                      Text(
                        '说明：${row.snapshot['remark']}',
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                      ),
                    Align(
                      alignment: Alignment.centerRight,
                      child: TextButton(
                        key:
                            row.canOpen
                                ? ValueKey(
                                  'duplicate-detail-${row.snapshot['id']}',
                                )
                                : null,
                        onPressed:
                            row.canOpen
                                ? () {
                                  if (!current()) return;
                                  Navigator.pop(context, row);
                                }
                                : null,
                        child: const Text('查看日程'),
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('保留原件并关闭'),
        ),
      ],
    );
  }
}
