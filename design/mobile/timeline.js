// All times are local minutes in a single demo day. Only pointer-up commits a drag.
let motion = null;
function gridMetrics() {
  const single = v === 3;
  const first = single ? day : week(day);
  const count = single ? 1 : 7;
  const step = single ? 83 : 64;
  return { single, first, count, step };
}
function geometry(e, lane, lanes, g) {
  const left = (e.d - g.first + lane / lanes) / g.count;
  const width = 1 / (g.count * lanes);
  return {
    top: (e.s * g.step) / 60 + 1 + 'px',
    // Leave room for touch hit-testing at the exact start of the next free slot.
    height: Math.max(12, ((e.e - e.s) * g.step) / 60 - (g.single ? 2 : 3)) + 'px',
    left: `calc(${100 * left}% + 1.5px)`,
    width: `calc(${100 * width}% - 3px)`,
  };
}
function eventBlock({ event: e, lane, lanes }, g) {
  const draft = e === ghost;
  const picked = draft || e.id === selected;
  const c = draft ? 'accentP' : color(e);
  const compact = !g.single && lanes === 2;
  const title = g.single ? e.t : compact ? e.short : e.t.replaceAll(' ', '').slice(0, 4);
  const showTime = g.single || (!compact && e.e - e.s >= 60);
  const description = e.remark || e.loc || proj(e.p)?.name || '';
  const geo = Object.entries(geometry(e, lane, lanes, g))
    .map(([k, v]) => k + ':' + v)
    .join(';');
  const classes = [
    'tEvent',
    'ptint',
    picked ? 'picked' : '',
    g.single ? 'dayP' : '',
    lanes === 2 ? 'twinP' : '',
    draft ? 'ghostP' : '',
    !draft && !picked && (past(e) || e.done) ? 'pastP' : '',
    e.e - e.s <= 30 ? 'brief' : '',
  ].join(' ');
  const edge = (kind) => `<i class="knobP" data-end="${kind}" aria-hidden="true"></i>`;
  const gap = ((now - e.s) * g.step) / 60;
  const timePlacement =
    !g.single && g.first <= today && today < g.first + g.count && gap > 44 && gap < 62
      ? 'belowScan'
      : '';
  const content = draft
    ? `<b>${ico('plus', 18)}${g.single ? esc(e.t || '新建日程') : ''}</b>`
    : `<span class="tTxt">
     <span><b class="${e.done ? 'finished' : ''}">${esc(title)}</b>${showTime ? '<small class="' + timePlacement + '">' + (g.single ? span(e) : hm(e.s)) + '</small>' : ''}</span>
     ${g.single ? `<span class="pDesc">${esc(description)}${e.due ? '<small>' + dueText(e) + ' 截止</small>' : ''}</span>` : ''}
    </span>`;
  return btn(
    draft ? 'draft' : 'item:' + e.id,
    edge('start') + content + edge('end'),
    classes,
    (draft ? '新建日程' : e.t) + ' ' + md(e.d) + ' ' + span(e),
    `data-block="${draft ? 'draft' : e.id}" aria-pressed="${picked}" style="--tone:var(--${c});${geo}"`,
  );
}
function timeGrid() {
  const g = gridMetrics(),
    { first, count, step, single } = g;
  const { lanes, overflow } = PaceTime.projectLanes(projects, first, first + count - 1);
  const hasNow = first <= today && today < first + count;
  const axis = join(
    times(
      24,
      (i) => `<div class="hrP" style="top:${i * step}px">
  <span>${hasNow && Math.abs(now - i * 60) < 16 ? '' : hm(i * 60)}</span></div>`,
    ),
  );
  const columns = join(
    times(count, (i) =>
      btn(
        'blank:' + (first + i),
        '',
        'timeCol ' + (first + i === day ? 'chosenP' : ''),
        '在' + md(first + i) + '新建日程',
        `style="left:${(100 * i) / count}%;width:${100 / count}%"`,
      ),
    ),
  );
  const blocks = join(
    times(count, (i) => {
      const list = events(first + i);
      if (ghost?.d === first + i) list.push(ghost);
      return join(PaceTime.layout(list).map((row) => eventBlock(row, g)));
    }),
  );
  const scan = hasNow
    ? `<div class="scanP" style="top:${(step * now) / 60}px">
     <span>${hm(now)}</span>${ib('notes', 'note', '记录当前时段', 19, '')}</div>`
    : '';
  const projectsBar = `<button type="button" class="projectBand" data-a="lines" aria-label="选择在日历显示的项目线" style="height:${Math.max(25, lanes * 6 + 8)}px">
     <span class="lineLabel">项目线${overflow ? ' +' + overflow : ''}</span>
     <span class="projectRail">${ranges(first, count)}${lanes ? '' : '选择项目 ' + ico('down', 12)}</span></button>`;
  return `${strip(!single)}${projectsBar}
   <div class="tlP"><div class="timeBoard" style="--step:${step}px" data-step="${step}">
    ${columns}${axis}${blocks}${scan}
   </div></div>${timeDock()}`;
}
function timeDock() {
  const e = ghost || byId(selected);
  const pend = pending();
  const dismiss = ib('deselect', 'close', '取消选择', 17, 'dismiss');
  if (!e && !queue)
    return `<div class="dockP">
   ${btn('waiting', `<div class="handleP"></div>${ico('tray', 22)}<b>待安排 <em>${pend.length}</em></b><small class="ptrunc push">${esc(pend[0]?.t || '')}</small>${ico('up', 15)}`, 'queueP', '查看待安排任务')}
   ${btn('new', ico('plus', 20) + '新建日程', 'dockAdd')}
 </div>`;
  if (!e)
    return `<div class="dockP">${dismiss}<b class="push ptrunc">${esc(queue.t)}</b><span>选择空档</span>${btn('schedule:' + queue.id, '填时间', 'dockAdd')}</div>`;
  const overlaps = conflicts(e);
  const note = overlaps.length
    ? '与「' +
      overlaps[0].t +
      '」重叠 ' +
      (Math.min(e.e, overlaps[0].e) - Math.max(e.s, overlaps[0].s)) +
      ' 分钟'
    : e.loc || e.remark;
  const title = esc(e.t || '新建日程');
  return `<div class="pickedDock">
   <div class="dockP">
    ${dismiss}
    ${btn(ghost ? 'draft' : 'info:' + e.id, `<b class="ptrunc">${title} ${ghost ? '' : ico('next', 14)}</b><span>${wk(e.d)}　${span(e)}</span>`, 'dockInfo push')}
    ${btn(ghost ? 'draft' : 'edit:' + e.id, ico('edit', 16) + (ghost ? '填写日程' : '编辑'), 'dockAdd')}
   </div>
   ${note && !ghost ? `<div class="dockRemark ptrunc ${overlaps.length ? 'clash' : ''}">${esc(note)}</div>` : ''}
   <div class="nudges">
    ${btn('adjust:earlier', '提前 15 分')}${btn('adjust:later', '推迟 15 分')}
    ${btn('adjust:shorter', '缩短 15 分')}${btn('adjust:longer', '延长 15 分')}
   </div>
  </div>`;
}
function revealSelection() {
  const view = q('.tlP'),
    el = q('.tEvent.picked');
  if (!view || !el) return;
  if (el.offsetTop < view.scrollTop) view.scrollTop = el.offsetTop - 18;
  else if (el.offsetTop + el.offsetHeight > view.scrollTop + view.clientHeight)
    view.scrollTop = Math.min(
      el.offsetTop - 14,
      el.offsetTop + el.offsetHeight - view.clientHeight + 18,
    );
}
function pickBlank(d, ev) {
  const view = q('.tlP'),
    board = q('.timeBoard'),
    step = +board.dataset.step;
  const t = ((ev.clientY - board.getBoundingClientRect().top) / step) * 60;
  const s = ev.detail === 0 ? 540 : clamp(Math.round(t / 15) * 15, 0, 1424);
  const slot = { ...(queue || fresh()), d, s, e: Math.min(1439, s + 60) };
  if (PaceTime.wouldOverflow(data, slot)) return toast('这个时段已有两项日程');
  selected = lastTap = null;
  day = d;
  ghost = slot;
  render(view.scrollTop);
  revealSelection();
}
function adjustSelected(action) {
  const e = ghost || byId(selected);
  if (!e) return;
  const minutes = ['earlier', 'shorter'].includes(action) ? -15 : 15;
  const edge = ['earlier', 'later'].includes(action) ? 'move' : 'end';
  applyTime(e, PaceTime.shift(e, edge, minutes, 0, e.d, e.d), q('.tlP').scrollTop);
}
function applyTime(before, after, scroll) {
  if (PaceTime.wouldOverflow(data, after)) {
    render(scroll);
    toast('最多并列两项，已保留原时间');
    return;
  }
  if (before.d === after.d && before.s === after.s && before.e === after.e) {
    render(scroll);
    return;
  }
  if (before === ghost) {
    ghost = after;
    day = after.d;
    render(scroll);
    revealSelection();
    return;
  }
  if (before.series) {
    render(scroll);
    confirmSeries(after);
    return;
  }
  snapshot();
  Object.assign(before, after);
  day = after.d;
  selected = after.id;
  ghost = queue = null;
  render(scroll);
  revealSelection();
  toast(wk(day) + ' ' + span(after), true);
}

// Reflow only the old and new day. Keep the captured element alive until release.
function previewMove(m) {
  const g = m.grid;
  const delta = m.y - m.y0 + m.view.scrollTop - m.scroll0;
  const shiftDays = Math.round((m.x - m.x0) / m.colWidth);
  const proposal = PaceTime.shift(
    m.orig,
    m.kind,
    (delta * 60) / g.step,
    shiftDays,
    g.first,
    g.first + g.count - 1,
  );
  const signature = [proposal.d, proposal.s, proposal.e].join('/');
  if (m.signature === signature) return;
  m.signature = signature;
  m.proposal = proposal;
  const invalid = PaceTime.wouldOverflow(data, proposal);
  const affected = new Set([m.orig.d, proposal.d, m.lastDay]);
  m.lastDay = proposal.d;
  for (const d of affected) {
    if (d == null) continue;
    const list = events(d).filter((e) => e !== m.orig);
    if (d === proposal.d && !invalid) list.push(proposal);
    for (const { event, lane, lanes } of PaceTime.layout(list)) {
      const node = event === proposal ? m.el : m.nodes.get(event.id);
      if (!node) continue;
      Object.assign(node.style, geometry(event, lane, lanes, g));
      node.classList.toggle('twinP', lanes === 2);
    }
  }
  if (invalid) Object.assign(m.el.style, geometry(proposal, 0, 1, g));
  m.el.classList.toggle('denied', invalid);
  const overlap = conflicts(proposal).length > 0;
  m.preview.classList.toggle('denied', invalid);
  m.preview.textContent =
    wk(proposal.d) + '  ' + span(proposal) + (invalid ? ' · 已满' : overlap ? ' · 并列' : '');
  for (const node of m.board.querySelectorAll('.timeCol'))
    node.classList.toggle('chosenP', node.dataset.a === 'blank:' + proposal.d);
}
function autoScroll(timestamp = performance.now()) {
  const m = motion;
  if (!m || !m.dragging) return;
  const rect = m.view.getBoundingClientRect();
  const edge = 16;
  const direction = m.y < rect.top + edge ? -1 : m.y > rect.bottom - edge ? 1 : 0;
  // A drop on the first/last visible tick must not move the scale under the finger.
  // Scroll only after dwelling at an edge, at the same speed on 60 Hz and 120 Hz.
  if (direction !== m.edgeDirection) {
    m.edgeDirection = direction;
    m.edgeSince = timestamp;
    m.edgeOrigin = m.view.scrollTop;
  }
  const elapsed = timestamp - m.edgeSince - 380;
  if (direction && elapsed > 0) {
    m.view.scrollTop = m.edgeOrigin + direction * elapsed * 0.14;
    previewMove(m);
  }
  m.raf = requestAnimationFrame(autoScroll);
}
function startMove(ev) {
  const el = ev.target.closest('[data-block]');
  if (!el || motion || ev.button !== 0 || !ev.isPrimary) return;
  const orig = el.dataset.block === 'draft' ? ghost : byId(el.dataset.block);
  const view = q('.tlP'),
    board = q('.timeBoard'),
    grid = gridMetrics();
  motion = {
    id: ev.pointerId,
    orig,
    el,
    board,
    view,
    grid,
    colWidth: board.clientWidth / grid.count,
    kind: ev.target.dataset.end || 'move',
    x0: ev.clientX,
    y0: ev.clientY,
    x: ev.clientX,
    y: ev.clientY,
    scroll0: view.scrollTop,
    touch: ev.pointerType === 'touch',
    at: performance.now(),
  };
  el.setPointerCapture(ev.pointerId);
}
function movePointer(ev) {
  const m = motion;
  if (!m || ev.pointerId !== m.id) return;
  m.x = ev.clientX;
  m.y = ev.clientY;
  const dx = m.x - m.x0,
    dy = m.y - m.y0;
  if (!m.dragging && !m.scrolling) {
    if (Math.hypot(dx, dy) < 5) return;
    // A quick vertical swipe on an unselected card scrolls the day.
    m.scrolling =
      m.touch &&
      m.kind === 'move' &&
      !m.el.classList.contains('picked') &&
      Math.abs(dy) > Math.abs(dx) &&
      performance.now() - m.at < 220;
    if (!m.scrolling) {
      m.dragging = true;
      lastTap = null;
      m.el.classList.add('movingP', 'picked');
      m.nodes = new Map(qa('[data-block]').map((el) => [+el.dataset.block, el]));
      m.preview = document.createElement('div');
      m.preview.className = 'movePreview';
      q('.screenP').append(m.preview);
      m.preview.style.top = m.view.offsetTop - 9 + 'px';
      autoScroll();
    }
  }
  if (m.scrolling) {
    m.view.scrollTop = m.scroll0 - dy;
    return;
  }
  previewMove(m);
}
function cancelMove() {
  if (!motion) return;
  const m = motion;
  motion = null;
  cancelAnimationFrame(m.raf);
  if (m.el.hasPointerCapture(m.id)) m.el.releasePointerCapture(m.id);
  if (m.dragging) render(m.view.scrollTop);
}
function endMove(ev) {
  const m = motion;
  if (!m || ev.pointerId !== m.id) return;
  motion = null;
  cancelAnimationFrame(m.raf);
  if (!m.dragging && !m.scrolling) return;
  blocked = Date.now() + 180;
  if (m.dragging) applyTime(m.orig, m.proposal, m.view.scrollTop);
}
function bindTimeGestures() {
  host.addEventListener('pointerdown', startMove);
  host.addEventListener('pointermove', movePointer);
  host.addEventListener('pointerup', endMove);
  for (const type of ['pointercancel', 'lostpointercapture'])
    host.addEventListener(type, (ev) => {
      if (motion?.id === ev.pointerId) cancelMove();
    });
  host.addEventListener('contextmenu', (ev) => {
    if (ev.target.closest('[data-block]')) ev.preventDefault();
  });
  window.addEventListener('blur', cancelMove);
}
