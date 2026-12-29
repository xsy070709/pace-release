'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const { layout, wouldOverflow, shift, projectLanes } = require('../time-math.js');

const item = (id, s, e, d = 23) => Object.freeze({ id, d, s, e });
const slots = (rows) => rows.map(({ event, lane, lanes }) => [event.id, lane, lanes]);

test('传递重叠的一组共用列宽，前一项结束后复用左列', () => {
  const items = Object.freeze([
    item(3, 600, 660),
    item(2, 570, 630),
    item(1, 540, 600),
    item(4, 660, 720),
  ]);
  assert.deepEqual(slots(layout(items)), [
    [1, 0, 2],
    [2, 1, 2],
    [3, 0, 2],
    [4, 0, 1],
  ]);
  assert.deepEqual(layout([]), []);
});

test('同刻开始和嵌套时段的列序稳定，零时长截止点不占列', () => {
  const items = [item(1, 450, 680), item(3, 480, 600), item(2, 480, 600), item(4, 540, 540)];
  assert.deepEqual(slots(layout(items)), [
    [1, 0, 3],
    [2, 1, 3],
    [3, 2, 3],
  ]);
  assert.deepEqual(slots(layout(items.reverse())), [
    [1, 0, 3],
    [2, 1, 3],
    [3, 2, 3],
  ]);
});

test('预排跨越前后两项，只在同一时刻超过并列上限时阻止', () => {
  const adjacent = [item(1, 540, 600), item(2, 600, 660)];
  const draft = item(undefined, 540, 660);
  assert.equal(wouldOverflow(adjacent, draft), false);
  assert.equal(wouldOverflow([...adjacent, item(3, 599, 601)], draft), true);
  assert.equal(wouldOverflow(adjacent, draft, 1), true);
  assert.equal(wouldOverflow(adjacent, item(3, 660, 675), 1), false);
});

test('改期排除自身、不同日期和候选时段外的冲突', () => {
  const items = [item(0, 480, 620), item(1, 480, 620), item(2, 540, 600, 24), item(3, 300, 370)];
  assert.equal(wouldOverflow(items, item(0, 510, 570)), false);
  assert.equal(wouldOverflow(items, item(4, 510, 570)), true);
  assert.equal(wouldOverflow(items, item(4, 340, 410)), false);
  assert.equal(wouldOverflow(items, item(4, 540, 540)), false);
  assert.equal(wouldOverflow(items, item(4, 540, 600, null)), false);
});

test('平移吸附总偏移，原始分钟、时长和截止时间独立保留', () => {
  const event = Object.freeze({ ...item(1, 485, 550), due: 1080 });
  assert.deepEqual(shift(event, 'move', 22, 1, 21, 27), { ...event, d: 24, s: 500, e: 565 });
  assert.deepEqual(shift(event, 'move', -7.5, 0, 21, 27), { ...event, s: 470, e: 535 });
  assert.deepEqual(shift(event, 'move', 22, 0, 21, 27, 5), { ...event, s: 505, e: 570 });
});

test('向页面边缘平移，限制日期与当日范围，保留原时长', () => {
  const event = item(1, 540, 630);
  assert.deepEqual(shift(event, 'move', -700, -10, 21, 27), item(1, 0, 90, 21));
  assert.deepEqual(shift(event, 'move', 1000, 10, 21, 27), item(1, 1349, 1439, 27));
  assert.deepEqual(shift(event, 'move', 0, 2, 23, 23), event);
});

test('拖动端点锁定日期与另一端，最短 15 分钟', () => {
  const event = item(1, 540, 630);
  assert.deepEqual(shift(event, 'start', 200, 1, 21, 27), item(1, 615, 630));
  assert.deepEqual(shift(event, 'end', -200, -1, 21, 27), item(1, 540, 555));
  assert.deepEqual(shift(event, 'start', -900, 0, 21, 27), item(1, 0, 630));
  assert.deepEqual(shift(event, 'end', 900, 0, 21, 27), item(1, 540, 1439));
});

test('项目线过滤隐藏和窗口外项目，裁剪后包含结束日并复用空行', () => {
  const a = Object.freeze({ idx: 1, start: 14, end: 22 });
  const b = Object.freeze({ idx: 2, start: 22, end: 25 });
  const c = Object.freeze({ idx: 3, start: 23, end: 30 });
  const projects = Object.freeze([
    c,
    b,
    a,
    { idx: 4, start: 20, end: 24, visible: false },
    { idx: 5, start: 28, end: 30 },
  ]);
  assert.deepEqual(projectLanes(projects, 21, 27), {
    bars: [
      { project: a, start: 21, end: 22, lane: 0 },
      { project: b, start: 22, end: 25, lane: 1 },
      { project: c, start: 23, end: 27, lane: 0 },
    ],
    lanes: 2,
    overflow: 0,
  });
});

test('七行限制只作用于同时进行的项目，隐藏一项即可释放位置', () => {
  const projects = Array.from({ length: 8 }, (_, idx) => ({ idx, start: 23, end: 23 }));
  projects.push({ idx: 8, start: 24, end: 24 });
  const week = projectLanes(projects, 21, 27);
  assert.equal(week.lanes, 7);
  assert.equal(week.overflow, 1);
  assert.equal(week.bars.length, 8);
  projects[0].visible = false;
  const day = projectLanes(projects, 23, 23);
  assert.equal(day.overflow, 0);
  assert.equal(day.bars.length, 7);
  assert.equal(
    day.bars.some((bar) => bar.project.idx === 0),
    false,
  );
  assert.deepEqual(projectLanes(projects, 25, 25), { bars: [], lanes: 0, overflow: 0 });
});
