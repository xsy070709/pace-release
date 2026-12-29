part of 'main.dart';

extension FocusViews on PaceState {
  bool get focusRunning => focusData['end'] is int;

  int get _focusDuration => (focusData['minutes'] as int?) ?? 25;

  int get _focusRemaining {
    final end = focusData['end'] as int?;
    if (end != null) {
      return math.max(
        0,
        ((end - currentTime.millisecondsSinceEpoch) / 1000).ceil(),
      );
    }
    return (focusData['remaining'] as int?) ?? _focusDuration * 60;
  }

  Map<String, dynamic> get _focusHistory =>
      Map<String, dynamic>.from(focusData['history'] as Map? ?? {});

  String _focusDate(DateTime value) =>
      '${value.year}-${pad(value.month)}-${pad(value.day)}';

  List<int> get _focusDays {
    final t = currentTime;
    final todayDate = DateTime(t.year, t.month, t.day);
    final history = _focusHistory;
    return List.generate(7, (index) {
      final d = DateTime(
        todayDate.year,
        todayDate.month,
        todayDate.day - 6 + index,
      );
      return (history[_focusDate(d)] as int?) ?? 0;
    });
  }

  int get focusWeekMinutes => _focusDays.fold(0, (a, b) => a + b);

  void tickFocus() {
    final end = focusData['end'] as int?;
    if (end == null || currentTime.millisecondsSinceEpoch < end) return;
    final history = _focusHistory;
    final dateKey = _focusDate(DateTime.fromMillisecondsSinceEpoch(end));
    history[dateKey] = ((history[dateKey] as int?) ?? 0) + _focusDuration;
    focusData['history'] = history;
    focusData.remove('end');
    focusData.remove('remaining');
    recordFocusForSync(dateKey, _focusDuration);
    changed();
    toast('专注完成，已记录 $_focusDuration 分钟');
  }

  void _focusStartPause() {
    if (focusRunning && _focusRemaining == 0) {
      tickFocus();
      return;
    }
    if (focusRunning) {
      focusData['remaining'] = _focusRemaining;
      focusData.remove('end');
    } else {
      focusData['end'] =
          currentTime.millisecondsSinceEpoch + _focusRemaining * 1000;
      focusData.remove('remaining');
    }
    changed();
  }

  void _focusReset() {
    focusData.remove('end');
    focusData.remove('remaining');
    changed();
  }

  Widget focusChart({_WorkspacePalette? colors}) {
    final values = _focusDays;
    final maximum = math.max(1, values.reduce(math.max));
    final todayDate = currentTime;
    return SizedBox(
      height: 110,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: List.generate(7, (index) {
          final d = DateTime(
            todayDate.year,
            todayDate.month,
            todayDate.day - 6 + index,
          );
          return Expanded(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                Expanded(
                  child: Align(
                    alignment: Alignment.bottomCenter,
                    child: Tooltip(
                      message: '${values[index]} 分钟',
                      child: Container(
                        width: 28,
                        height:
                            values[index] == 0
                                ? 3
                                : math.max(8.0, 75.0 * values[index] / maximum),
                        decoration: BoxDecoration(
                          color:
                              index == 6
                                  ? colors?.blue ?? const Color(0xff171717)
                                  : colors?.border ?? const Color(0xffd8d8d8),
                          borderRadius: BorderRadius.circular(10),
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  weekdays[d.weekday - 1],
                  style: TextStyle(
                    color: colors?.secondary ?? _workspaceColors.secondary,
                    fontSize: 12,
                  ),
                ),
              ],
            ),
          );
        }),
      ),
    );
  }

  // Capture the timer itself, not the seconds shown on the ticking clock.
  // The same button slot can mean "start" once a running session completes.
  (_WorkspaceScope, ObjectKey, int, int?, int?) get _focusControls => (
    activeScope,
    ObjectKey(focusData),
    _focusDuration,
    focusData['end'] as int?,
    focusData['remaining'] as int?,
  );

  Widget focusPage() {
    final controls = _focusControls;
    // The key drops old gestures after a rebuild. Check the callback too:
    // a pointer can be released before the next frame is drawn.
    bool current() => mounted && controls == _focusControls;
    final seconds = _focusRemaining;
    final started = focusRunning || focusData['remaining'] != null;
    return SingleChildScrollView(
      key: const PageStorageKey("focus"),
      padding: const EdgeInsets.all(24),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 680),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextButton.icon(
                onPressed: () => showPage(5),
                icon: const Icon(Icons.arrow_back, size: 18),
                label: const Text('概览'),
              ),
              const SizedBox(height: 12),
              Text(
                '专注',
                style: TextStyle(
                  fontSize: 28,
                  fontWeight: FontWeight.bold,
                  color: _workspaceColors.text,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                '留一点时间，专心做好眼前的事',
                style: TextStyle(color: _workspaceColors.secondary),
              ),
              const SizedBox(height: 24),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(
                  horizontal: 20,
                  vertical: 32,
                ),
                decoration: BoxDecoration(
                  color: _workspaceColors.surface,
                  borderRadius: BorderRadius.circular(24),
                  border: Border.all(color: _workspaceColors.border),
                ),
                child: Column(
                  key: ValueKey(controls),
                  children: [
                    Text(
                      focusRunning
                          ? '专注中'
                          : started
                          ? '已暂停'
                          : '准备开始',
                      style: TextStyle(color: _workspaceColors.secondary),
                    ),
                    const SizedBox(height: 16),
                    Text(
                      '${pad(seconds ~/ 60)}:${pad(seconds % 60)}',
                      style: TextStyle(
                        fontSize: 64,
                        fontWeight: FontWeight.w300,
                        color: _workspaceColors.text,
                      ),
                    ),
                    const SizedBox(height: 16),
                    Wrap(
                      spacing: 8,
                      alignment: WrapAlignment.center,
                      children:
                          [15, 25, 45, 60]
                              .map(
                                (minutes) => ChoiceChip(
                                  label: Text('$minutes 分钟'),
                                  selected: _focusDuration == minutes,
                                  onSelected:
                                      started
                                          ? null
                                          : (_) {
                                            if (!current()) return;
                                            focusData['minutes'] = minutes;
                                            changed();
                                          },
                                ),
                              )
                              .toList(),
                    ),
                    const SizedBox(height: 24),
                    Wrap(
                      spacing: 12,
                      alignment: WrapAlignment.center,
                      children: [
                        FilledButton.icon(
                          style: FilledButton.styleFrom(
                            backgroundColor: _workspaceColors.scheme.primary,
                            foregroundColor: _workspaceColors.scheme.onPrimary,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 24,
                              vertical: 15,
                            ),
                          ),
                          onPressed: () {
                            if (current()) _focusStartPause();
                          },
                          icon: Icon(
                            focusRunning ? Icons.pause : Icons.play_arrow,
                          ),
                          label: Text(
                            focusRunning
                                ? '暂停'
                                : started
                                ? '继续'
                                : '开始专注',
                          ),
                        ),
                        if (started)
                          OutlinedButton(
                            onPressed: () {
                              if (current()) _focusReset();
                            },
                            child: const Text('重置'),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 20),
              Container(
                padding: const EdgeInsets.all(24),
                decoration: BoxDecoration(
                  color: _workspaceColors.surface,
                  borderRadius: BorderRadius.circular(24),
                  border: Border.all(color: _workspaceColors.border),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      '近 7 天专注',
                      style: TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '$focusWeekMinutes 分钟',
                      style: TextStyle(color: _workspaceColors.secondary),
                    ),
                    const SizedBox(height: 16),
                    focusChart(colors: _workspaceColors),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
