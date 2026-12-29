// 日程用左闭右开的分钟区间，项目包含结束日。两者共用空闲列分配。
(() => {
  'use strict';

  function reserve(ends, start, end, limit = Infinity) {
    let lane = ends.findIndex((freeAt) => freeAt <= start);
    if (lane < 0) lane = ends.length;
    if (lane >= limit) return -1;
    ends[lane] = end;
    return lane;
  }

  // 每次传入一天的日程。传递重叠的整组日程都使用该组的峰值列数。
  function layout(events) {
    const sorted = events
      .filter((event) => event.s < event.e)
      .sort((a, b) => a.s - b.s || a.e - b.e || a.id - b.id);
    const rows = [];
    const ends = [];
    let groupStart = 0;
    let groupEnd = -Infinity;

    function finishGroup() {
      for (let i = groupStart; i < rows.length; i++) rows[i].lanes = ends.length;
      groupStart = rows.length;
      ends.length = 0;
    }

    for (const event of sorted) {
      if (event.s >= groupEnd) finishGroup();
      const lane = reserve(ends, event.s, event.e);
      rows.push({ event, lane, lanes: 0 });
      groupEnd = Math.max(groupEnd, event.e);
    }
    finishGroup();
    return rows;
  }

  function wouldOverflow(events, candidate, max = 2) {
    const { id, d, s, e } = candidate;
    if (d == null || s >= e) return false;
    // 只计算新时段内已有日程的并发峰值，改期时排除原位置。
    const overlaps = events.filter(
      (event) => event.d === d && (id == null || event.id !== id) && event.s < e && event.e > s,
    );
    return max < 1 || layout(overlaps).some((row) => row.lanes >= max);
  }

  const clamp = (value, min, max) => Math.max(min, Math.min(max, value));
  const lastMinute = 1439;
  const minDuration = 15;

  // 从按下时的原始位置计算总偏移。只吸附增量，保留原日程的零散分钟数。
  function shift(event, kind, deltaMinutes, deltaDays, firstDay, lastDay, snap = 15) {
    if (!Number.isFinite(snap) || snap <= 0) throw new RangeError('吸附间隔须为正数');
    const delta = Math.sign(deltaMinutes) * Math.round(Math.abs(deltaMinutes) / snap) * snap;
    const { s, e, d } = event;
    switch (kind) {
      case 'start':
        return { ...event, s: clamp(s + delta, 0, e - minDuration) };
      case 'end':
        return { ...event, e: clamp(e + delta, s + minDuration, lastMinute) };
      case 'move': {
        const duration = e - s;
        const start = clamp(s + delta, 0, lastMinute - duration);
        const day = clamp(d + deltaDays, firstDay, lastDay);
        return { ...event, d: day, s: start, e: start + duration };
      }
      default:
        throw new RangeError('未知拖动方式');
    }
  }

  function projectLanes(projects, firstDay, lastDay, max = 7) {
    const sorted = projects
      .filter(
        (p) => p.visible !== false && p.start <= p.end && p.start <= lastDay && p.end >= firstDay,
      )
      .sort((a, b) => a.start - b.start || b.end - a.end || a.idx - b.idx);
    const bars = [];
    const ends = [];
    for (const project of sorted) {
      const start = Math.max(firstDay, project.start);
      const end = Math.min(lastDay, project.end);
      const lane = reserve(ends, start, end + 1, max);
      if (lane >= 0) bars.push({ project, start, end, lane });
    }
    return { bars, overflow: sorted.length - bars.length, lanes: ends.length };
  }

  const api = { layout, wouldOverflow, shift, projectLanes };
  if (typeof module !== 'undefined' && module.exports) module.exports = api;
  else globalThis.PaceTime = api;
})();
