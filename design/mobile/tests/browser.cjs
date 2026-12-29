// Optional browser integration tests. Run with a locally installed Playwright.
const { test, before, after } = require('node:test');
const assert = require('node:assert/strict');
const path = require('node:path');
const { pathToFileURL } = require('node:url');
const { chromium } = require('playwright');
const index = pathToFileURL(path.join(__dirname, '..', 'index.html')).href;
let browser;
before(async () => {
  browser = await chromium.launch({ executablePath: process.env.CHROME_PATH });
});
after(async () => {
  await browser?.close();
});

function mobile(name, run) {
  test(name, async (t) => {
    const page = await browser.newPage({
      locale: 'zh-CN',
      hasTouch: true,
      isMobile: true,
      viewport: { width: 390, height: 820 },
    });
    const errors = [];
    page.on('pageerror', (error) => errors.push(error.message));
    t.after(async () => {
      await page.close();
      assert.deepEqual(errors, []);
    });
    page.setDefaultTimeout(2500);
    await page.goto(index);
    const find = (selector) => page.locator(selector);
    const action = (id) => find(`[data-a="${id}"]`).first();
    const click = (id) => action(id).click();
    const event = (label) => find(`.tEvent[aria-label^="${label}"]`);
    const check = async (label, time) =>
      assert.ok(
        (await event(label).first().getAttribute('aria-label')).includes(time),
        label + ' ' + time,
      );
    const submit = () => find('.editP [type="submit"]').click();
    const drag = async (target, dx, dy) => {
      const box = await target.boundingBox();
      const x = box.x + box.width / 2,
        y = box.y + box.height / 2;
      await page.mouse.move(x, y);
      await page.mouse.down();
      await page.mouse.move(x + dx, y + dy, { steps: 8 });
      await page.mouse.up();
      await page.waitForTimeout(200);
    };
    await run({ page, find, action, click, event, check, submit, drag });
  });
}

mobile(
  '开始时间直接改为 11:45 并点保存，结束时间仍为 12:30',
  async ({ find, click, check, submit }) => {
    await click('new');
    await find('[name=title]').fill('评审复盘');
    await find('[name=start]').fill('11:45');
    assert.equal(await find('[name=end]').inputValue(), '12:30');
    assert.match(await find('.presets .on').innerText(), /45/);
    await submit();
    await check('评审复盘', '12月23日 11:45–12:30');
    await click('undo');
    assert.equal(await find('[aria-label^=评审复盘]').count(), 0);
  },
);

mobile('周表拖到相邻日期，分栏与撤销', async ({ event, check, find, drag, click }) => {
  await drag(event('修改图表'), (await find('.timeBoard').boundingBox()).width / 7, 0);
  await check('修改图表', '12月25日 09:00–10:30');
  assert.match(await find('.dockRemark').innerText(), /重叠 20 分钟/);
  const left = await event('修改图表').boundingBox(),
    right = await event('报告归档').boundingBox();
  assert.ok(left.x + left.width <= right.x);
  await click('undo');
  await check('修改图表', '12月24日 09:00–10:30');
});

mobile(
  '切到当天，拖动下边缘和上边缘，双击改名',
  async ({ action, find, event, drag, check, submit }) => {
    await action('wh:23').dblclick();
    assert.equal(await find('.timeCol').count(), 1);
    const card = event('原型评审');
    await drag(card.locator('[data-end=end]'), 0, 42);
    await check('原型评审', '10:00–12:00');
    await drag(card.locator('[data-end=start]'), 0, -42);
    await check('原型评审', '09:30–12:00');
    await card.dblclick();
    await find('[name=title]').fill('设计评审');
    await submit();
    await check('设计评审', '09:30–12:00');
  },
);

mobile(
  '并列日程独立改期，截止时间不跟着移动，阻止第三项重叠',
  async ({ click, find, event, check, submit }) => {
    await click('view:3');
    await event('答辩彩排').tap();
    await click('adjust:later');
    await check('答辩彩排', '13:15–14:45');
    await check('设备联调', '13:30–15:00');
    assert.match(await find('.dockRemark').innerText(), /重叠 75 分钟/);
    await find('.dockInfo').click();
    assert.match(await find('.sheetP').innerText(), /15:00 截止/);
    await click('close');
    await click('deselect');
    await click('new');
    await find('[name=title]').fill('第三项');
    await find('[name=start]').fill('13:30');
    await find('[name=end]').fill('14:30');
    await submit();
    assert.match(await find('[role=alert]').innerText(), /两项/);
    await click('close');
    assert.equal(await event('第三项').count(), 0);
  },
);

mobile('点空档预选，移动并调整时长，再点确认', async ({ page, find, check, drag, submit }) => {
  const rect = await find('.timeBoard').boundingBox();
  await page.touchscreen.tap(rect.x + (rect.width * 2.5) / 7, rect.y + (rect.height * 11.5) / 24);
  await drag(find('.ghostP'), rect.width / 7, 0);
  await drag(find('.ghostP [data-end=end]'), 0, -32);
  await find('.ghostP').tap();
  await find('[name=title]').fill('确认讲稿');
  await submit();
  await check('确认讲稿', '12月24日 11:30–12:00');
});

mobile('项目线跨视图隐藏，仍显示原日程，刷新后保留偏好', async ({ page, find, check, click }) => {
  const lines = () => find('[data-project="1"]').count();
  assert.equal(await lines(), 1);
  await click('tab:1');
  await click('line:1');
  await click('tab:0');
  assert.equal(await lines(), 0);
  await check('原型评审', '10:00–11:30');
  for (const v of [1, 3]) {
    await click('view:' + v);
    assert.equal(await lines(), 0);
    assert.ok((await find('[data-project="2"]').count()) > 0);
  }
  await page.reload();
  assert.equal(await lines(), 0);
  await click('lines');
  await click('line:1');
  await click('close');
  assert.equal(await lines(), 1);
});

mobile('待安排任务选空档，年、月、周与日程单联动', async ({ page, find, click, check, submit }) => {
  await click('waiting');
  await find('[data-a^="choose:"]').first().click();
  const rect = await find('.timeBoard').boundingBox();
  await page.mouse.click(rect.x + (rect.width * 2.5) / 7, rect.y + (rect.height * 11.5) / 24);
  await click('draft');
  assert.equal(await find('[name=title]').inputValue(), '打印讲义');
  await submit();
  await check('打印讲义', '12月23日 11:30–12:30');
  await click('view:0');
  await find('[data-num="23"]').click();
  await click('week:23');
  await check('打印讲义', '12月23日 11:30–12:30');
  await click('view:4');
  await click('focus');
  assert.ok((await find('.pAg').innerText()).includes('打印讲义'));
});

mobile(
  '重复系列原子保存，后续发生三重冲突时不写入第一项',
  async ({ find, click, event, submit }) => {
    await click('new');
    await find('[name=title]').fill('冲突测试');
    await find('[name=startDay]').fill('2026-12-22');
    await find('[name=start]').fill('13:30');
    await find('[name=end]').fill('14:00');
    await find('.editP summary').first().click();
    await find('[name=repeat]').selectOption('每天');
    await find('[name=until]').fill('2026-12-24');
    await submit();
    assert.match(await find('[role=alert]').innerText(), /12月23日/);
    assert.equal(await event('冲突测试').count(), 0);
  },
);
