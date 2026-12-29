const fresh = (task = false, schedule = true) => {
  let s = day === today ? 660 : 540;
  while (schedule && s < 1320 && events(day).some((e) => e.s < s + 60 && e.e > s)) s += 15;
  return {
    t: '',
    d: schedule ? day : null,
    task,
    s,
    e: s + 60,
    priority: 3,
    p: 0,
    group: 0,
    rem: 15,
    loc: '',
    remark: '',
    due: task ? day * 1440 + 1080 : 0,
  };
};
function readTime(input) {
  const m = /^(\d{1,2})(?::?(\d{2}))?$/.exec(input.value.trim().replace('：', ':'));
  if (!m || Number(m[1]) > 23 || Number(m[2]) >= 60) return NaN;
  return Number(m[1]) * 60 + Number(m[2] || 0);
}
function edit(e) {
  editing = { ...e };
  const o = (v, x, label = x) =>
    `<option value="${esc(x)}" ${v == x ? 'selected' : ''}>${esc(label)}</option>`;
  const d = e.d ?? day;
  const minDue = ymd(Math.floor(e.due / 1440)) + 'T' + hm(e.due % 1440);
  sheet(
    e.id
      ? '编辑事项'
      : e.fromNote
        ? e.d === null
          ? '移入项目'
          : '加入日程'
        : e.d === null
          ? '新建任务'
          : '新建日程',
    `<form class="editP">
  <input aria-label="标题" required name="title" placeholder="标题" value="${esc(e.t)}" maxlength="80" autocomplete="off">
  <div class="typeP"><label><input name="schedule" type="checkbox" ${e.d !== null ? 'checked' : ''}> 日程</label><label><input name="task" type="checkbox" ${e.task ? 'checked' : ''}> 任务</label></div>
  <div class="fieldsP" data-set="schedule"><label>日期<input type="date" name="startDay" value="${ymd(d)}"></label>
    <div class="when">
      <label>开始<input aria-label="开始" inputmode="numeric" name="start" maxlength="5" value="${hm(e.s)}"></label>
      <label>结束<input aria-label="结束" inputmode="numeric" name="end" maxlength="5" value="${hm(e.e)}"></label>
    </div>
    <div class="presets">${join([15, 30, 45, 60, 90].map((t) => `<button type="button" data-duration="${t}">${t} 分钟</button>`))}</div>
  </div>
  <div class="fieldsP" data-set="task"><label>截止时间<input type="datetime-local" name="deadline" value="${e.due ? minDue : ''}"></label></div>
  <div class="fieldsP"><label>重要性<select name="level">${join(times(5, (i) => o(e.priority, i + 1, i + 1 + ' 级' + (i === 2 ? ' · 一般' : ''))))}</select></label>
  <label>所属项目<select name="project">${o(e.p, 0, '无项目')}${join(projects.map((p) => o(e.p, p.idx, p.name)))}</select></label>
  <label data-sub>子项目<select name="sub"></select></label></div>
  <details ${e.rep ? 'open' : ''}><summary>重复与提醒</summary><div class="fieldsP"><label>提醒<select name="alarm">${join([0, 15, 30, 60].map((t) => o(e.rem, t, t ? '提前 ' + t + ' 分钟' : '不提醒')))}</select></label><label data-set="schedule">重复<select name="repeat">${join(['不重复', '每天', '每周', '每月'].map((t) => o(e.rep || '不重复', t)))}</select></label>
  <label data-until>重复至<input type="date" name="until" value="${ymd(e.until || d + 28)}"></label></div></details>
  <details><summary>地点与详情</summary><div class="fieldsP"><label>地点<input name="loc" value="${esc(e.loc)}" placeholder="添加地点"></label><textarea name="remark" aria-label="详情" placeholder="添加详情">${esc(e.remark)}</textarea></div></details>
  <div role="alert" class="warnP" hidden></div>
  <div class="prow formBtns">${btn('close', '取消', 'secondaryP')}<button class="primaryP" type="submit">保存</button></div></form>`,
    'edit',
  );
  const form = q('.editP'),
    f = form.elements;
  // Editing either endpoint must never change the other on blur or submit.
  for (const field of [f.start, f.end]) {
    field.onfocus = () => field.select();
    field.onclick = () => field.select();
    field.oninput = () => markDuration();
  }
  const markDuration = () =>
    qa('[data-duration]').forEach((b) => {
      b.classList.toggle('on', +b.dataset.duration === readTime(f.end) - readTime(f.start));
    });
  for (const b of qa('[data-duration]'))
    b.onclick = () => {
      const s = readTime(f.start);
      if (!Number.isFinite(s)) return f.start.focus();
      f.end.value = hm(Math.min(1439, s + Number(b.dataset.duration)));
      markDuration();
    };
  function update(from) {
    if (!f.task.checked && !f.schedule.checked)
      (from === f.task ? f.schedule : f.task).checked = true;
    for (const x of qa('[data-set]')) x.hidden = !f[x.dataset.set].checked;
    q('[data-until]').hidden = f.repeat.value === '不重复' || !f.schedule.checked;
    const p = proj(f.project.value);
    q('[data-sub]').hidden = !p || !f.task.checked;
    if (!from || from === f.project)
      f.sub.innerHTML = p ? join(p.groups.map((g, i) => o(e.group, i, g))) : '';
    if (from === f.startDay && f.startDay.value) f.until.value = ymd(dayOf(f.startDay.value) + 28);
    if (from === f.start && Number.isFinite(readTime(f.start))) {
      f.start.value = hm(readTime(f.start));
    }
    if (from === f.end && Number.isFinite(readTime(f.end))) {
      f.end.value = hm(readTime(f.end));
    }
    markDuration();
    if (from === f.task && f.task.checked && !f.deadline.value)
      f.deadline.value = (f.startDay.value || ymd(d)) + 'T18:00';
  }
  update();
  form.onchange = (ev) => update(ev.target);
  if (!e.t) f.title.focus({ preventScroll: true });
  form.onsubmit = (ev) => {
    ev.preventDefault();
    const error = (t) => {
      const a = q('.editP .warnP');
      a.hidden = false;
      a.textContent = t;
      a.scrollIntoView({ block: 'nearest' });
    };
    const t = f.title.value.trim(),
      s = readTime(f.start),
      end = readTime(f.end),
      plan = f.schedule.checked,
      task = f.task.checked,
      nd = plan ? dayOf(f.startDay.value) : null,
      p = +f.project.value,
      dl = f.deadline.value,
      due =
        task && dl
          ? dayOf(dl.slice(0, 10)) * 1440 + Number(dl.slice(11, 13)) * 60 + Number(dl.slice(14, 16))
          : 0,
      rep = plan && f.repeat.value !== '不重复' ? f.repeat.value : null,
      until = dayOf(f.until.value);
    if (!t) return error('请填写标题');
    if (plan && (!Number.isFinite(nd) || !(end - s >= 15)))
      return error('请检查日期和时间，日程至少 15 分钟');
    if (rep && (!Number.isFinite(until) || until <= nd || until > num(yr(nd) + 1, mo(nd), dt(nd))))
      return error('重复结束日期须晚于开始日期，跨度最长一年');
    if (plan && PaceTime.wouldOverflow(data, { d: nd, s, e: end, id: e.id }))
      return error('这个时段已经有两项并行日程，请调整时间');
    const value = {
      ...e,
      t,
      d: nd,
      s,
      e: end,
      short: t === e.t && e.short ? e.short : t.slice(0, 2),
      priority: +f.level.value,
      p,
      group: +f.sub.value,
      rem: +f.alarm.value,
      loc: f.loc.value.trim(),
      remark: f.remark.value,
      task,
      due,
      rep,
      until: rep ? until : 0,
      done: task && !!e.done,
    };

    if (e.series) confirmSeries(value);
    else save(value);
  };
}
function confirmSeries(value) {
  editing = value;
  sheet(
    '应用到哪些日程？',
    btn('scope:one', '仅此次', 'listP') +
      btn('scope:later', '此次及以后', 'listP') +
      btn('scope:all', '整个系列', 'listP'),
    'scope',
  );
}
function save(value, scope) {
  // Stage the whole series before committing. A later collision rejects every change.
  value = { ...value };
  let remaining = data.slice(),
    nextId = seq;
  const prev = byId(value.id),
    p = proj(value.p);
  let d = value.d,
    until = value.until;
  if (scope === 'one') value.rep = null;
  if (scope === 'all' || scope === 'later') {
    const affected = data.filter(
      (x) => x.series === prev.series && (scope === 'all' || x.d >= prev.d),
    );
    if (scope === 'all' && d !== null) {
      const diff = prev.d - Math.min(...affected.map((x) => x.d));
      d -= diff;
      if (value.due) value.due -= diff * 1440;
    }
    remaining = remaining.filter((x) => !affected.includes(x));
  }
  if (prev) remaining = remaining.filter((x) => x.id !== value.id);
  const id = value.id || ++nextId,
    series = value.rep ? ++nextId : null;
  const additions = [{ ...value, id, d, series }];
  if (series) {
    for (let i = 1; i <= 366; i++) {
      let next =
        value.rep === '每月'
          ? num(yr(d), mo(d) + i, dt(d))
          : d + i * (value.rep === '每天' ? 1 : 7);
      if (next > until || next > num(yr(d) + 1, mo(d), dt(d))) break;
      if (value.rep === '每月' && dt(next) !== dt(d)) continue;
      additions.push({
        ...value,
        id: ++nextId,
        d: next,
        series,
        due: value.due ? value.due + (next - d) * 1440 : 0,
      });
    }
  }
  for (const item of additions) {
    if (PaceTime.wouldOverflow(remaining, item)) {
      const err = q('.editP .warnP');
      const message = md(item.d) + ' 已有两项并列日程，本次未保存';
      if (!err) return toast(message);
      err.hidden = false;
      err.textContent = message;
      err.scrollIntoView({ block: 'nearest' });
      return;
    }
    remaining.push(item);
  }
  snapshot();
  seq = nextId;
  data = remaining;
  if (p) p.fold = false;
  ghost = null;
  queue = null;
  selected = null;
  lastTap = null;
  if (value.d !== null) day = value.d;
  if (value.d === null && (page === 0 || page === 2)) page = 1;
  if (value.d !== null && (page === 2 || page === 1 || (!value.task && page === 3))) {
    page = 0;
    v = 3;
  }
  if (isGrid()) selected = (additions.find((x) => x.d === day) || additions[0]).id;
  render(undo.page === page && undo.v === v && isGrid() ? undo.scroll : undefined);
  revealSelection();
  toast(
    value.d === null ? '已加入任务列表' : series ? '已保存重复日程' : '已保存 · ' + span(value),
    true,
  );
}
