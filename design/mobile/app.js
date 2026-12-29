const icons = {
  cal: 'M5 5h14a2 2 0 012 2v12a2 2 0 01-2 2H5a2 2 0 01-2-2V7a2 2 0 012-2ZM3 10h18M8 3v4m8-4v4M8 14h2m3 0h2M8 17h2',
  folder: 'M3 7a2 2 0 012-2h5l2 2h7a2 2 0 012 2v9a2 2 0 01-2 2H5a2 2 0 01-2-2ZM3 11h18',
  note: 'M14 21H5a1 1 0 01-1-1V4a1 1 0 011-1h10l4 4v4m-5-8v5h5M8 9h3m-3 4h6m-6 4h3m2 4 1-4 6-6 2 2-6 6Z',
  quad: 'M4 4h6v6H4zM14 4h6v6h-6zM4 14h6v6H4zM14 14h6v6h-6z',
  plus: 'M12 4v16M4 12h16',
  prev: 'm15 6-6 6 6 6',
  next: 'm9 6 6 6-6 6',
  down: 'm6 9 6 6 6-6',
  up: 'm6 15 6-6 6 6',
  close: 'm6 6 12 12M6 18 18 6',
  tick: 'm5 12 4 4 10-10',
  circle: 'M21 12a9 9 0 11-18 0 9 9 0 0118 0Z',
  ok: 'M21 12a9 9 0 11-18 0 9 9 0 0118 0Zm-13 0 3 3 5-6',
  locate: 'M20 12a8 8 0 11-16 0 8 8 0 0116 0ZM12 2v5m0 10v5M2 12h5m10 0h5M12 11v2',
  clock: 'M21 12a9 9 0 11-18 0 9 9 0 0118 0ZM12 7v5l3 2',
  flag: 'M5 21V4c6-4 8 4 15 0v10c-7 4-9-4-15 0',
  tray: 'm3 13 3-9h12l3 9v6H3ZM3 13h5l1 2h6l1-2h5',
  pin: 'M19 10c0 5-7 11-7 11s-7-6-7-11a7 7 0 1114 0ZM14.5 10a2.5 2.5 0 11-5 0 2.5 2.5 0 015 0',
  edit: 'm5 15 12-12 4 4L9 19l-6 2ZM14 6l4 4',
  addCal: 'M10 21H5a2 2 0 01-2-2V7a2 2 0 012-2h14a2 2 0 012 2v4M3 10h18M8 3v4m8-4v4m1 7v8m-4-4h8',
  list: 'M8 6h13M8 12h13M8 18h13M3 6h.5M3 12h.5M3 18h.5',
};
const ico = (n, w = 20) =>
  `<svg width="${w}" height="${w}" viewBox="0 0 24 24" aria-hidden="true" fill="none" stroke="currentColor" stroke-width="1.85" stroke-linecap="round" stroke-linejoin="round"><path d="${icons[n]}"/></svg>`;
const esc = (t) =>
  String(t ?? '')
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;');
const btn = (a, c, cl = '', label = '', attr = '') =>
  `<button type="button" data-a="${a}" class="${cl}" ${label ? 'aria-label="' + esc(label) + '"' : ''} ${attr}>${c}</button>`;
const ib = (a, n, l, s = 20, cl = 'icoP') => btn(a, ico(n, s), cl, l);
const join = (a) => a.join(''),
  times = (n, f) => Array.from({ length: n }, (_, i) => f(i)),
  pad = (n) => ('0' + n).slice(-2);
const epoch = Date.UTC(2026, 10, 30),
  date = (d) => new Date(epoch + d * 86400000),
  num = (y, m, d) => (Date.UTC(y, m, d) - epoch) / 86400000;
const dayOf = (t) => Math.round((Date.parse(t + 'T00:00:00Z') - epoch) / 86400000);
const yr = (d) => date(d).getUTCFullYear(),
  mo = (d) => date(d).getUTCMonth(),
  dt = (d) => date(d).getUTCDate(),
  wd = (d) => (date(d).getUTCDay() + 6) % 7;
const week = (d) => d - wd(d),
  weekdays = [...'一二三四五六日'],
  md = (d) => mo(d) + 1 + '月' + dt(d) + '日',
  ymd = (d) => date(d).toISOString().slice(0, 10);
const wk = (d) => '周' + weekdays[wd(d)],
  hm = (t) => pad(Math.floor(t / 60)) + ':' + pad(t % 60),
  span = (e) => hm(e.s) + '–' + hm(e.e);
// Fixed sample clock shared by every calendar view and the test fixtures.
const now = 650,
  today = 23,
  stamp = today * 1440 + now,
  cur = (e) => e.d === today && e.s <= now && e.e > now,
  past = (e) => e.d * 1440 + e.e <= stamp;
const clamp = (x, m, M) => Math.max(m, Math.min(M, x)),
  tone = (c) => 'style="--tone:var(--' + c + ')"';
const titles = ['年', '月', '周', '日', '日程单'],
  full = ['年视图', '月视图', '周视图', '日视图', '日程单'],
  tabs = ['日历', '项目', '笔记', '四象限'];
const projectSeed = [
  ['课程答辩', 'blueP', 14, 25],
  ['物理实验', 'jade', 22, 30],
  ['生活', 'amber', 26, 29],
];
const detail = ['', '理科楼 302', '实验室 B207', '东区运动场'];
const holidays = { 1: '', 7: '大雪', 22: '冬至', 25: '圣诞节', 32: '元旦' };
const statusBar = `<div class="statusP"><span class="push">10:50</span><svg width="17" height="12" viewBox="0 0 17 12" fill="currentColor"><rect y="8" width="3" height="4" rx=".7"/><rect x="4.5" y="6" width="3" height="6" rx=".7"/><rect x="9" y="3" width="3" height="9" rx=".7"/><rect x="13.5" width="3" height="12" rx=".7"/></svg><svg width="16" height="13" viewBox="0 0 16 13" fill="none" stroke="currentColor" stroke-width="2.2"><path d="M1 4Q8-2 15 4M3.5 7Q8 3 12.5 7M6 10Q8 8 10 10"/></svg><svg width="24" height="12" viewBox="0 0 24 12" fill="currentColor"><rect x=".6" y=".6" width="20.5" height="10.8" rx="3" fill="none" stroke="currentColor"/><rect x="2.2" y="2.1" width="16.6" height="7.8" rx="1.5"/><rect x="22.3" y="4" width="1.5" height="4" rx=".75"/></svg></div>`;

const host = document.getElementById('pace-mobile');
let v = 2,
  day = today,
  page = 0,
  queue = null,
  ghost = null,
  seq = 0,
  editing = null,
  sheetState = '',
  toastTimer,
  daytap,
  blocked = 0,
  navTrail = [],
  backPage = 0;
let selected = null,
  lastTap = null,
  undo = null,
  noteSource = null;
const isGrid = () => page === 0 && (v === 2 || v === 3);
const projectKey = 'pace:mobile:lines:v1';
function isVisible(index) {
  try {
    return localStorage.getItem(projectKey + ':' + index) !== 'off';
  } catch {
    return true;
  }
}

const projects = projectSeed.map(([name, c, start, end], idx) => ({
  name,
  c,
  start,
  end,
  idx: idx + 1,
  visible: isVisible(idx + 1),
  fold: idx > 0,
  groups: idx === 0 ? ['讲稿与展示', '现场准备'] : idx === 1 ? ['实验记录'] : ['个人安排'],
}));
let data = [],
  notes = {};
const add = (
  d,
  s,
  e,
  t,
  p = 0,
  short = '',
  remark = '',
  priority = 3,
  due = 0,
  task = false,
  group = 0,
) =>
  data.push({
    id: ++seq,
    d,
    s,
    e,
    t,
    p,
    short: short || t.slice(0, 2),
    remark,
    priority,
    due,
    task: task || !!due,
    done: false,
    loc: detail[p] || '',
    group,
    rem: 15,
  });
add(2, 540, 600, '选题讨论', 1, '选题');
add(3, 840, 930, '查找文献', 2, '文献');
add(5, 570, 630, '羽毛球', 3, '球赛');
add(8, 540, 640, '实验预习', 2, '预习');
add(10, 960, 1020, '组会', 1);
add(12, 630, 720, '公园写生', 3, '写生');
add(14, 600, 660, '小组分工', 1, '分工');
add(15, 780, 840, '测量数据', 2, '测量');
add(17, 870, 960, '模型演示', 1, '演示');
add(18, 540, 660, '数据整理', 2, '整理');
add(19, 960, 1050, '游泳', 3);
add(21, 510, 595, '方案讨论', 1, '讨论');
add(21, 740, 830, '午间跑步', 3, '跑步');
add(22, 585, 690, '文献精读', 2, '文献');
add(22, 840, 960, '原型走查', 1, '走查');
add(23, 495, 555, '小组晨会', 1, '晨会', '确认展示分工');
add(23, 600, 690, '原型评审', 1, '评审', '确认月历布局与拖动手势', 5);
add(23, 780, 870, '答辩彩排', 1, '彩排', '按顺序演练，每组 8 分钟', 4, 23 * 1440 + 900);
add(23, 810, 900, '设备联调', 2, '联调', '测试采样器和显示屏', 3, 0, false, 0);
add(23, 960, 1020, '提交讲稿', 1, '讲稿', '请附上演示链接', 5, 23 * 1440 + 1080);
add(23, 1110, 1200, '物理实验', 2, '实验', '测量两组电压数据');
add(24, 540, 630, '修改图表', 2, '图表', '', 3, 0, true);
add(24, 750, 840, '二组答辩', 1, '答辩', '带上打印版讲义', 5);
add(25, 610, 690, '报告归档', 1, '归档', '', 4, 25 * 1440 + 1320);
add(25, 840, 940, '实验分析', 2, '分析');
add(26, 525, 645, '周末骑行', 3, '骑行');
add(26, 760, 840, '朋友午餐', 3, '午餐');
add(27, 670, 750, '读书会', 0, '读书');
add(27, 875, 970, '数据复查', 2, '复查');
add(28, 720, 840, '实验小结', 2, '小结');
add(29, 600, 690, '课程复盘', 1, '复盘');
add(30, 780, 900, '整理器材', 2, '器材');
add(31, 1020, 1140, '跨年聚餐', 3, '聚餐');
add(null, 0, 0, '打印讲义', 1, '讲义', '双面打印 6 份', 3, 24 * 1440 + 600, true, 1);
add(null, 0, 0, '整理实验记录', 2, '记录', '补上误差分析', 4, 48 * 1440 + 1080);
add(null, 0, 0, '预约球场', 3, '球场', '', 2, 37 * 1440 + 720);
const proj = (p) => projects.find((x) => x.idx === +p),
  color = (e) => proj(e.p)?.c || 'violet',
  byId = (id) => data.find((e) => e.id === +id);
const events = (d) => data.filter((e) => e.d === d).sort((a, b) => a.s - b.s || a.e - b.e);
const pending = () => data.filter((e) => e.task && !e.done && e.d === null);
const dueText = (e) =>
  e.due
    ? (Math.floor(e.due / 1440) === today ? '今天' : md(Math.floor(e.due / 1440))) +
      ' ' +
      hm(e.due % 1440)
    : '';
const active = () => events(day).find(cur) || events(day).find((e) => !past(e)) || events(day)[0];
const q = (s) => host.querySelector(s),
  qa = (s) => [...host.querySelectorAll(s)];
const bottom = () =>
  `<nav class="tabsP" aria-label="主导航">${join(tabs.map((n, i) => btn('tab:' + i, '<span>' + ico(['cal', 'folder', 'note', 'quad'][i], 21) + '</span>' + n, i === page ? 'onP' : '', n, i === page ? 'aria-current="page"' : '')))}</nav>`;
const fab = () =>
  `<div class="floatingP" >${v === 4 && page === 0 ? ib('focus', 'locate', '定位当前日程', 19, 'locateP') : ''}${ib('new', 'plus', page === 3 ? '添加任务和日程' : page === 1 ? '新建项目或任务' : '添加日程', 28, 'fabP')}</div>`;

function titleBar() {
  const label = v === 0 ? yr(day) + '年' : yr(day) + '年' + (mo(day) + 1) + '月';
  const nav = join(
    titles.map((n, i) =>
      btn('view:' + i, n, i === v ? 'onP' : '', full[i], 'aria-pressed="' + (v === i) + '"'),
    ),
  );
  return `<header class="phd">
    ${navTrail.length ? ib('back', 'prev', '返回', 22, 'icoP backP') : ''}
    ${btn(v === 0 ? 'view:1' : 'view:0', label + ico('down', 15), 'pTitle', '切换年月')}
    <span class="push"></span>
    ${ib('prev', 'prev', '上一页', 19)}${btn('today', '今天', 'todayP')}${ib('next', 'next', '下一页', 19)}
   </header><nav class="segP" aria-label="日历视图">${nav}</nav>`;
}

const strip = (inWeek = false) =>
  `<div class="pStrip" ${inWeek ? 'style="margin:0;padding:4px 7px 8px 42px"' : ''}>${join(
    times(7, (i) => {
      const d = week(day) + i;
      return btn(
        (inWeek ? 'wh:' : 'date:') + d,
        `<small class="${i > 4 ? 'redP' : ''}">${inWeek ? weekdays[i] : wk(d)}</small><b class="${d === today ? 'todayDot' : ''}">${dt(d)}</b>`,
        d === day ? 'activeP' : '',
        md(d) + ' ' + wk(d),
      );
    }),
  )}</div>`;
function yearView() {
  return (
    '<div class="yearP">' +
    join(
      times(12, (i) => {
        let f = num(yr(day), i, 1),
          n = num(yr(day), i + 1, 1) - f;
        return btn(
          'month:' + f,
          `<strong>${i + 1}月</strong><span class="yDays">${join(weekdays.map((t) => '<span>' + t + '</span>'))}${join(times(wd(f), () => '<span></span>'))}${join(times(n, (j) => `<span data-num="${f + j}" class="${f + j === today ? 'todayDot' : wd(f + j) > 4 ? 'redP' : ''}">${j + 1}</span>`))}</span>`,
          '',
          yr(day) + '年' + (i + 1) + '月',
        );
      }),
    ) +
    '</div>'
  );
}

function ranges(first, n, month = false) {
  const { bars } = PaceTime.projectLanes(projects, first, first + n - 1);
  return join(
    bars.map(({ project: p, start, end, lane }) => {
      const offset = month ? 'bottom:' + (2 + lane * 4) : 'top:' + (4 + lane * 6);
      return `<i class="spanP" data-project="${p.idx}" aria-label="${esc(p.name)} ${md(p.start)}至${md(p.end)}" style="--tone:var(--${p.c});left:calc(${((start - first) / n) * 100}% + 2px);width:calc(${((end - start + 1) / n) * 100}% - 4px);${offset}px"></i>`;
    }),
  );
}
function lineSwitch(p) {
  const on = p.visible !== false;
  return btn(
    'line:' + p.idx,
    '日历线<i></i>',
    'lineSwitch',
    p.name + ' · 在日历显示项目线',
    'role="switch" aria-checked="' + on + '"',
  );
}
function projectLines() {
  sheet(
    '项目线',
    join(
      projects.map(
        (p) => `<div class="listP">
    <i class="swatch" ${tone(p.c)}></i>
    <span class="push">${esc(p.name)}<small>${md(p.start)} – ${md(p.end)}</small></span>
    ${lineSwitch(p)}
   </div>`,
      ),
    ),
    'lines',
  );
}
function toggleLine(p) {
  const inSheet = sheetState === 'lines',
    sc = (q('.tlP') || q('.pScroll'))?.scrollTop;
  p.visible = p.visible === false;
  if (p.idx <= projectSeed.length) {
    try {
      localStorage.setItem(projectKey + ':' + p.idx, p.visible ? 'on' : 'off');
    } catch {}
  }
  render(sc);
  if (inSheet) projectLines();
}

function monthView() {
  const f = num(yr(day), mo(day), 1),
    start = week(f),
    rows = Math.ceil((num(yr(day), mo(day) + 1, 1) - start) / 7);
  const items = events(day),
    peek = items.filter((e) => !past(e));
  let visible = peek.length ? peek : items;
  return `<div class="pWeekNames">${join(weekdays.map((w, i) => '<span class="' + (i > 4 ? 'redP' : '') + '">' + w + '</span>'))}</div><div class="mBody" style="--tracks:${times(
    rows,
    (r) => {
      let b = start + r * 7,
        busy = times(7, (i) => b + i).some((d) => holidays[d] && events(d).length > 1);
      let h = 62 + PaceTime.projectLanes(projects, b, b + 6).lanes * 4;
      return 'minmax(' + (busy ? h + 16 : h) + 'px,' + (busy ? 1.27 : 1) + 'fr)';
    },
  ).join(' ')}">${join(
    times(rows, (r) => {
      const base = start + r * 7;
      return (
        '<div class="mRow">' +
        join(
          times(7, (i) => {
            let d = base + i,
              list = events(d),
              hot = list.filter((e) => e.priority >= 4).sort((a, b) => b.priority - a.priority)[0],
              holiday = holidays[d];
            if (hot) list = [hot, ...list.filter((e) => e !== hot)];
            let count = rows === 6 || holiday || list.length > 2 ? 1 : 2;
            let chips = join(
              list
                .slice(0, count)
                .map(
                  (e) =>
                    `<span class="mChip ptint ${e === hot ? 'focusP' : ''} ${past(e) || e.done ? 'pastP' : ''}" ${tone(color(e))}>${esc(e.short)}</span>`,
                ),
            );
            return `<div class="mCell ${d === day ? 'chosenP' : ''} ${mo(day) !== mo(d) ? 'dimP' : ''}">${btn('week:' + d, `<b class="${d === today ? 'todayDot' : i > 4 ? 'redP' : ''}">${dt(d)}</b>${holiday ? '<i>' + holiday + '</i>' : ''}${chips}`, 'mDay', md(d) + ' 进入周视图')}${list.length > count ? btn('peek:' + d, '+' + (list.length - count), 'moreP', '查看' + md(d) + '全部日程') : ''}</div>`;
          }),
        ) +
        ranges(base, 7, true) +
        '</div>'
      );
    }),
  )}</div><div class="peekP">${btn('peek:' + day, `<b>${day === today ? '今天' : md(day)} · ${wk(day)}</b><small>${items.length} 项日程</small>${ico('up', 15)}`, 'pSum')}${join(visible.slice(0, 2).map((e) => btn('item:' + e.id, `<i></i><small>${span(e)}</small><b class="ptrunc">${esc(e.t)}</b>${cur(e) ? '<em>进行中</em>' : ''}`, 'peekRow ' + (past(e) ? 'pastP' : ''), '', tone(color(e))))) || '<small>还没有日程</small>'}</div>`;
}

function agendaRow(e) {
  const running = cur(e);
  return `<div class="agRow ptint ${running ? 'ongoingP' : ''} ${past(e) ? 'pastP' : ''}" data-eid="${e.id}" ${tone(color(e))}><div class="timeP">${hm(e.s)}<small>${hm(e.e)}</small></div>${e.task ? ib('check:' + e.id, e.done ? 'ok' : 'circle', '标记完成', 18, 'checkP') : ''}${btn('item:' + e.id, `<b class="ptrunc ${e.done ? 'finished' : ''}">${esc(e.t)}</b><span class="agInfo ptrunc">${e.due ? dueText(e) + ' 截止' : esc(e.loc || e.remark || '个人日程')}</span>`, 'push')}${running ? '<span class="agTag">进行中</span>' : ''}</div>`;
}
function agenda() {
  const dates = [
    ...new Set([day, ...data.filter((e) => e.d !== null && e.d > day).map((e) => e.d)]),
  ].sort((a, b) => a - b);
  return (
    strip() +
    `<div class="pScroll pAg">${join(
      dates.map((d) => {
        let mark = false;
        return (
          btn(
            'day:' + d,
            `<span class="pBig">${pad(dt(d))}</span><b>${mo(d) + 1 + '月 · '}${wk(d)}</b><span class="push"></span><small>${d === today ? '今天' : events(d).length + ' 项'}</small>${ico('next', 15)}`,
            'pAgDate',
          ) +
          (join(
            events(d).map((e) => {
              let line = '';
              if (d === today && !mark && !past(e)) {
                mark = true;
                line = `<div class="agNow">${hm(now)}<i></i>${ib('notes', 'note', '记录此刻', 19, '')}</div>`;
              }
              return (
                line +
                agendaRow(e) +
                (cur(e)
                  ? btn(
                      'notes',
                      ico('note', 16) +
                        ' 评审记录 · ' +
                        (notes.notes?.docs[0]?.rows?.filter((x) => x.k === 'c' && !x.ok).length ??
                          2) +
                        ' 项待办 ' +
                        ico('next', 14),
                      'noteCue',
                    )
                  : '')
              );
            }),
          ) || '<div class="emptyP">当天没有日程</div>')
        );
      }),
    )}</div>`
  );
}
function taskRow(e, choose = false) {
  return `<div class="listP">${e.task ? ib('check:' + e.id, e.done ? 'ok' : 'circle', e.done ? '取消完成' : '完成任务', 18) : ico('clock', 18)}${btn((choose ? 'choose:' : 'item:') + e.id, `<span class="${e.done ? 'finished' : ''}">${esc(e.t)}</span><small>${e.d === null ? '待安排' : md(e.d) + ' ' + span(e)}${e.due ? ' · ' + dueText(e) + ' 截止' : ''}</small>`, 'push', '', 'style="text-align:left"')}${e.d === null && !e.done ? btn((choose ? 'choose:' : 'schedule:') + e.id, choose ? '选空档' : '排日程', 'pillP') : ib('item:' + e.id, 'next', '查看详情', 16)}</div>`;
}
function projectView() {
  let start = week(day);
  const list = projects.map((p) => [
    p,
    data.filter((e) => e.p === p.idx && (e.task || e.d === null)),
  ]);
  const ranges = join(
    projects
      .filter((p) => p.end >= start && p.start < start + 7)
      .map((p) =>
        btn(
          'fold:' + p.idx,
          esc(p.name),
          'ptint ptrunc',
          '展开' + p.name,
          `style="--tone:var(--${p.c});grid-column:${Math.max(1, p.start - start + 1)}/${Math.min(8, p.end - start + 2)}"`,
        ),
      ),
  );
  return `<header class="phd"><h2 class="push">项目</h2>${ib('pweek:-7', 'prev', '上周')}<small>${mo(day) + 1}月</small>${ib('pweek:7', 'next', '下周')}</header><div class="pScroll" style="padding-bottom:75px"><div class="projPlan">${join(times(7, (i) => '<small style="' + (i + start === today ? 'color:var(--accentP);font-weight:bold' : '') + '">' + dt(i + start) + '</small>'))}${ranges}</div>${join(list.map(([p, es]) => `<section class="projBox"><div class="projHead">${btn('fold:' + p.idx, `${ico('folder', 21)}<span class="push"><b>${esc(p.name)}</b>${md(p.start)} – ${md(p.end)}</span><span>${es.filter((e) => e.done).length} / ${es.length}</span>${ico(p.fold ? 'next' : 'down', 17)}`, 'projTitle ptint', '', tone(p.c))}${lineSwitch(p)}</div>${p.fold ? '' : '<div class="treeP">' + join(p.groups.map((g, i) => `<div class="prow" style="padding:9px 0 2px"><b class="push">${esc(g)}</b>${ib('subtask:' + p.idx + ':' + i, 'plus', '添加子任务', 17)}</div>${join(es.filter((e) => e.group === i).map((e) => taskRow(e)))}`)) + btn('group:' + p.idx, '＋ 子项目', 'noteCue') + '</div>'}</section>`))}${data.some((e) => !e.p && e.task) ? '<div class="projBox"><h3>收集箱</h3>' + join(data.filter((e) => !e.p && e.task).map((e) => taskRow(e))) + '</div>' : ''}</div>`;
}
function quadView() {
  let todo = data.filter((e) => e.task && !e.done),
    arr = todo.filter((e) => e.due && e.due - stamp <= 365 * 1440).sort((a, b) => a.due - b.due);
  let pos = [],
    extra = [],
    max = 365 * 24,
    threshold = 72;
  function place(e) {
    let h = Math.max(0, (e.due - stamp) / 60),
      x =
        h <= threshold
          ? 18 + (14 * h) / threshold
          : 68 + (14 * Math.log(h / threshold)) / Math.log(max / threshold),
      y = [0, 86, 73, 59, 23, 10][e.priority];
    const collision = () => pos.some((o) => Math.abs(o.x - x) < 33 && Math.abs(o.y - y) < 12.8);
    if (collision()) {
      x = x < 50 ? 32 : 68;
      y = e.priority >= 4 ? 36 : 86;
    }
    if (collision()) {
      y = e.priority >= 4 ? 10 : 59;
    }
    if (collision()) {
      extra.push(e);
      return '';
    }
    pos.push({ x, y });
    const late = e.due < stamp,
      txt = late
        ? '已逾期'
        : h < 1
          ? '不足 1 小时'
          : h < 24
            ? Math.floor(h) + ' 小时后'
            : Math.floor(h / 24) + ' 天后';
    return btn(
      'item:' + e.id,
      `<div class="ptrunc">${esc(e.t)}</div><small>${e.priority}级 · ${txt.replace(' 小时', '小时').replace(' 天', '天')}</small>`,
      'qDot',
      e.t + ' ' + dueText(e),
      `style="--tone:var(--${e.priority >= 4 ? (h <= threshold ? 'rose' : 'blueP') : h <= threshold ? 'amber' : 'jade'});--x:${x}%;--y:${y}%;--w:33%"`,
    );
  }
  let dots = join(arr.map(place));
  return `<header class="phd"><h2 class="push">四象限</h2>${btn('allTasks', '全部任务 ' + todo.length + ico('next', 15), 'pillP')}</header><div class="axisP">重要性 ↑<i></i>5 级</div><div class="quadP">${join(['重要且紧急', '重要不紧急', '紧急不重要', '不重要不紧急'].map((s, i) => `<div class="qCell" ${tone(['rose', 'blueP', 'amber', 'jade'][i])}>${s}</div>`))}${dots}</div><div class="axisP"><span>现在</span><i></i>3 天<i></i><span>1 年 →</span></div><div style="padding:12px 82px 20px 17px;min-height:72px">${btn('allTasks', extra.length ? '另有 ' + extra.length + ' 项重叠 · 展开' : '按截止时间排列 ' + ico('next', 14), 'noteCue')}</div>`;
}
function render(scroll) {
  if (page !== 2 && q('.noteHost') && notes.notes) {
    const ns = notes.notes,
      d = ns.docs[ns.i];
    if (d && !d.title.trim() && !d.rows.some((x) => x.src || x.t?.trim()) && ns.docs.length > 1) {
      ns.docs.splice(ns.i, 1);
      ns.i = ns.a = 0;
    }
  }
  sheetState = '';
  editing = null;
  const body =
    page === 0
      ? titleBar() +
        (v === 0 ? yearView() : v === 1 ? monthView() : v === 4 ? agenda() : timeGrid())
      : page === 1
        ? projectView()
        : page === 2
          ? '<div class="pScroll noteHost"></div>'
          : quadView();
  host.classList.toggle('isAgenda', page === 0 && v === 4);
  host.innerHTML =
    statusBar +
    '<div class="screenP">' +
    body +
    (isGrid() || (page === 0 && v === 0) || page === 2 ? '' : fab()) +
    '</div>' +
    bottom();
  if (page === 2) {
    let e = byId(noteSource) || active();
    window.paceNotes(q('.noteHost'), {
      store: notes,
      day: md(day) + ' ' + wk(day),
      title: e?.t || '查看当日',
      slot: e ? span(e) : '暂无安排',
      toDay: () => go(3),
      back: () => {
        page = backPage;
        render();
      },
      toTask: (t, scheduled) => {
        edit({ ...fresh(true, scheduled), t, p: 1, fromNote: true });
      },
    });
  }
  const tl = q('.tlP');

  if (tl) tl.scrollTop = scroll ?? (v === 3 ? 9.35 : 8.07) * Number(q('.timeBoard').dataset.step);
  else if (scroll !== undefined && q('.pScroll')) q('.pScroll').scrollTop = scroll;
}

function toast(s, undoable = false) {
  clearTimeout(toastTimer);
  q('.toastP')?.remove();
  host.insertAdjacentHTML(
    'beforeend',
    `<div role="status" class="toastP"><span>${esc(s)}</span>${undoable && undo ? btn('undo', '撤销') : ''}</div>`,
  );
  toastTimer = setTimeout(() => q('.toastP')?.remove(), undoable ? 5000 : 2200);
}
function snapshot() {
  // Editors and gestures replace events, so one snapshot undoes an entire series.
  undo = {
    items: data.map((x) => ({ ...x })),
    day,
    v,
    page,
    scroll: (q('.tlP') || q('.pScroll'))?.scrollTop,
  };
}
function restore() {
  if (!undo) return;
  data = undo.items;
  day = undo.day;
  v = undo.v;
  page = undo.page;
  selected = ghost = queue = null;
  const pos = undo.scroll;
  undo = null;
  render(pos);
  toast('已撤销');
}

function go(n, d = day, keep = false) {
  if (page === 0 && v !== n && !keep) {
    navTrail.push({ day, v });
    if (navTrail.length > 12) navTrail.shift();
  }
  page = 0;
  day = d;
  v = n;
  queue = ghost = selected = lastTap = null;
  render();
}
function pop() {
  const old = navTrail.pop();
  if (old) go(old.v, old.day, true);
}
function sheet(name, content, key = '') {
  q('.maskP')?.remove();
  sheetState = key;
  host.insertAdjacentHTML(
    'beforeend',
    `<div class="maskP"><div class="sheetP" role="dialog" aria-label="${esc(name)}"><div class="handleP"></div><div class="prow sheetTop"><h2 class="push">${esc(name)}</h2>${ib('close', 'close', '关闭', 17)}</div>${content}</div></div>`,
  );
}
function closeSheet() {
  q('.maskP')?.remove();
  sheetState = '';
  editing = null;
}
function conflicts(e) {
  return e.d === null ? [] : events(e.d).filter((x) => x.id !== e.id && x.s < e.e && e.s < x.e);
}
function info(e) {
  const clash = conflicts(e),
    row = (icon, text) =>
      `<div class="listP">${ico(icon, 18)}<span class="push">${esc(text)}</span></div>`;
  sheet(
    e.t,
    `${e.d !== null ? row('clock', md(e.d) + ' ' + wk(e.d) + '　' + span(e)) : row('tray', '待安排')}${e.due ? row('flag', dueText(e) + ' 截止　·　重要性 ' + e.priority + ' 级') : ''}${e.p ? row('folder', proj(e.p).name + (e.task ? ' / ' + proj(e.p).groups[e.group] : '')) : ''}${e.loc ? row('pin', e.loc) : ''}${e.remark ? row('note', e.remark) : ''}${e.rep ? row('cal', e.rep + '重复至 ' + md(e.until)) : ''}${join(clash.map((x) => `<div class="warnP">与「${esc(x.t)}」重叠 ${Math.min(x.e, e.e) - Math.max(x.s, e.s)} 分钟</div>`))}${e.task ? btn('check:' + e.id, ico(e.done ? 'ok' : 'circle', 18) + (e.done ? ' 已完成' : ' 标为完成'), 'listP') : ''}<div class="prow">${e.d === null ? btn('schedule:' + e.id, '排入日程', 'secondaryP') : btn('notes:' + e.id, '记笔记', 'secondaryP')}${btn('edit:' + e.id, '编辑', 'primaryP')}</div>`,
    'info',
  );
}

function taskSheet() {
  sheet(
    '待安排任务',
    join(pending().map((e) => taskRow(e, true))) || '<div class="emptyP">所有任务都已安排</div>',
    'waiting',
  );
}
function addProject(index = 0) {
  let p = proj(index);
  sheet(
    p ? '新建子项目' : '新建项目',
    `<form class="newProj"><div class="fieldsP"><input name="nameP" aria-label="项目名称" required placeholder="项目名称" maxlength="24">${p ? '' : `<label>开始<input type="date" name="firstP" value="${ymd(day)}" required></label><label>结束<input type="date" name="lastP" value="${ymd(day + 6)}" required></label><label>在日历显示项目线<input name="showLine" type="checkbox" checked></label>`}</div><div class="prow"><button class="primaryP" type="submit">创建</button></div></form>`,
  );
  q('.newProj').onsubmit = (ev) => {
    ev.preventDefault();
    let f = ev.target.elements,
      name = f.nameP.value.trim();
    if (!name) return;
    if (p) p.groups.push(name);
    else {
      let start = dayOf(f.firstP.value),
        end = dayOf(f.lastP.value);
      if (start > end) return toast('请检查起止日期');
      projects.unshift({
        name,
        idx: projects.length + 1,
        start,
        end,
        c: ['violet', 'rose', 'jade', 'blueP'][projects.length % 4],
        groups: ['待办'],
        visible: !!f.showLine.checked,
        fold: false,
      });
    }
    render();
  };
}
function toggle(e) {
  snapshot();
  e.done = !e.done;
  const before = sheetState,
    scroll = (q('.tlP') || q('.pScroll'))?.scrollTop;
  render(scroll);
  if (before === 'waiting') taskSheet();
  toast(e.done ? '已完成 · ' + e.t : '已恢复 · ' + e.t, true);
}
function act(a, el, ev) {
  let [key, arg, arg2] = a.split(':'),
    i = +arg,
    e = byId(i);
  const sc = (q('.tlP') || q('.pScroll'))?.scrollTop;
  switch (key) {
    case 'line':
      toggleLine(proj(i));
      break;
    case 'lines':
      projectLines();
      break;
    case 'undo':
      restore();
      break;
    case 'tab':
      selected = lastTap = noteSource = null;
      if (i === 2 && page !== 2) backPage = page;
      page = i;
      ghost = queue = null;
      render();
      break;
    case 'notes':
      noteSource = i || null;
      backPage = page;
      if (e && e.d !== null) day = e.d;
      else if (v === 2 || v === 4) day = today;
      page = 2;
      render();
      break;
    case 'view':
      go(i);
      break;
    case 'views':
      sheet(
        '日历视图',
        join(
          full.map((t, j) =>
            btn(
              'view:' + j,
              `<span class="push">${t}</span>${v === j ? ico('tick', 18) : ''}`,
              'listP',
            ),
          ),
        ),
      );
      break;
    case 'back':
      pop();
      break;
    case 'today':
      if (v === 0) go(1, today);
      else go(v, today, true);
      break;
    case 'prev':
    case 'next': {
      const direction = key === 'prev' ? -1 : 1;
      let d =
        v === 0
          ? num(yr(day) + direction, mo(day), 1)
          : v === 1
            ? num(yr(day), mo(day) + direction, 1)
            : day + (v === 3 ? 1 : 7) * direction;
      go(v, d, true);
      break;
    }
    case 'month':
      go(1, ev.target.dataset.num ? +ev.target.dataset.num : i);
      break;
    case 'week':
      go(2, i);
      break;
    case 'day':
      go(3, i);
      break;
    case 'date':
      day = i;
      selected = ghost = queue = null;
      render();
      break;
    case 'wh':
      if ((daytap?.i === i && Date.now() - daytap.at < 380) || ev.detail === 2) {
        daytap = null;
        go(3, i);
      } else {
        daytap = { i, at: Date.now() };
        day = i;
        ghost = selected = null;
        render(sc);
      }
      break;
    case 'peek':
      day = i;
      render();
      sheet(
        md(i) + ' · ' + wk(i),
        (join(events(i).map(agendaRow)) || '<div class="emptyP">还没有日程</div>') +
          '<div class="prow">' +
          btn('week:' + i, '查看这周', 'secondaryP') +
          btn('day:' + i, '查看当天', 'primaryP') +
          '</div>',
      );
      break;
    case 'focus':
      day = today;
      render();
      {
        const a = active();
        const node = a && q('[data-eid="' + a.id + '"]');
        if (node)
          q('.pAg').scrollTop +=
            node.getBoundingClientRect().top - q('.pAg').getBoundingClientRect().top - 43;
      }
      break;
    case 'new':
      if (page === 1)
        sheet('添加', btn('newProject', '新建项目', 'listP') + btn('task', '新建任务', 'listP'));
      else edit(fresh(page === 3, true));
      break;
    case 'newProject':
      addProject();
      break;
    case 'group':
      addProject(i);
      break;
    case 'task':
      edit(fresh(true, false));
      break;

    case 'item':
      if (!el.dataset.block) {
        info(e);
        break;
      }
      if (lastTap?.id === i && performance.now() - lastTap.t < 360) {
        lastTap = null;
        edit(e);
        break;
      }
      lastTap = { id: i, t: performance.now() };
      selected = i;
      day = e.d;
      ghost = queue = null;
      render(sc);
      revealSelection();
      break;
    case 'info':
      info(e);
      break;
    case 'adjust':
      adjustSelected(arg);
      break;
    case 'deselect':
      selected = ghost = queue = null;
      render(sc);
      break;
    case 'pickedDay':
      go(3, i);
      break;

    case 'close':
      closeSheet();
      break;
    case 'edit':
      edit(e);
      break;
    case 'scope':
      save(editing, arg);
      break;
    case 'check':
      toggle(e);
      break;
    case 'waiting':
      taskSheet();
      break;
    case 'choose':
      selected = null;
      queue = e;
      ghost = null;
      render(sc);
      toast('点空档安排「' + e.t + '」');
      break;
    case 'cancelGhost':
      ghost = null;
      queue = null;
      render(sc);
      break;

    case 'blank':
      pickBlank(i, ev);
      break;

    case 'draft':
      if (ghost) edit(ghost);
      break;
    case 'fold':
      proj(i).fold = !proj(i).fold;
      render(sc);
      break;
    case 'subtask':
      edit({ ...fresh(true, false), p: i, group: +arg2 });
      break;
    case 'schedule':
      {
        const slot = fresh();
        edit({ ...e, d: day, s: slot.s, e: slot.e });
      }
      break;
    case 'pweek':
      day += i;
      render();
      break;
    case 'allTasks':
      sheet(
        '待办任务',
        join(
          data
            .filter((x) => x.task && !x.done)
            .sort((a, b) => (a.due || Infinity) - (b.due || Infinity))
            .map((x) => taskRow(x)),
        ) || '<div class="emptyP">所有任务已完成</div>',
      );
      break;
  }
}
host.addEventListener('click', (ev) => {
  if (ev.target.classList.contains('maskP')) return closeSheet();
  const el = ev.target.closest('[data-a]');
  if (!el || (Date.now() < blocked && el.dataset.block)) return;
  act(el.dataset.a, el, ev);
});
host.addEventListener('keydown', (ev) => {
  if (ev.key === 'Escape') {
    if (motion) cancelMove();
    else if (q('.maskP')) closeSheet();
    else if (ghost || queue || selected) {
      ghost = queue = selected = null;
      render(q('.tlP')?.scrollTop);
    } else if (page === 0) pop();
  }
});
let gesture = null;
host.addEventListener('pointerdown', (ev) => {
  if (ev.target.closest('.queueP,.handleP,.pSum')) {
    const queueHit = ev.target.closest('.queueP'),
      summary = ev.target.closest('.pSum');
    gesture = {
      y: ev.clientY,
      mode: queueHit ? 'waiting' : summary ? 'peek' : 'sheet',
      button: queueHit || summary || ev.target,
    };
    gesture.button.setPointerCapture(ev.pointerId);
  }
});
host.addEventListener('pointercancel', () => {
  gesture = null;
});
host.addEventListener('pointerup', (ev) => {
  if (!gesture) return;
  let { mode, button, y } = gesture;
  gesture = null;
  if (mode === 'sheet' && ev.clientY - y > 36) closeSheet();
  else if (y - ev.clientY > 22 && mode === 'waiting' && !ghost && !queue) taskSheet();
  else if (y - ev.clientY > 22 && mode === 'peek') act('peek:' + day, button, ev);
  else return;
  blocked = Date.now() + 170;
});

bindTimeGestures();
render();
