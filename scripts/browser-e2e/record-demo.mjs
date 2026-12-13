import { chromium } from 'playwright';
import fs from 'node:fs';
import path from 'node:path';

const BASE = process.env.CS_BASE || 'http://127.0.0.1:18197';
const TOKEN = process.env.CS_TOKEN || 'dev-token';
const OUT = process.env.DEMO_VIDEO_DIR || 'tmp/demo-video';
fs.mkdirSync(OUT, { recursive: true });

const browser = await chromium.launch();
const context = await browser.newContext({
  viewport: { width: 1920, height: 1080 },
  recordVideo: { dir: OUT, size: { width: 1920, height: 1080 } },
});
await context.addInitScript((t) => sessionStorage.setItem('cs-token', t), TOKEN);
const page = await context.newPage();
const errors = [];
page.on('console', (m) => { if (m.type() === 'error') errors.push(m.text()); });
page.on('pageerror', (e) => errors.push(String(e)));

async function act(title, fn, holdMs = 1800) {
  const t0 = Date.now();
  await fn();
  await page.waitForTimeout(holdMs);
  console.log(`act ${title} (${Date.now() - t0} ms)`);
}

try {
  await page.goto(BASE + '/', { waitUntil: 'networkidle' });
  await page.waitForSelector('#demo-open:not([hidden])', { timeout: 15000 });

  await act('1 同屏对比：传统顺序阻塞 vs Aura 渐进并发', async () => {
    await page.click('#demo-open');
    await page.waitForSelector('#demo-view:not([hidden])');
    await page.click('#demo-start');
    await page.waitForFunction(() => {
      const n = document.querySelector('#demo-msg');
      return n && n.textContent.includes('完成');
    }, null, { timeout: 180000 });
  }, 2400);

  await act('2 活规则演化剧场：提案 → 影子回放 → 热生效 → 实时命中 → 回滚', async () => {
    await page.click('#demo-close');
    await page.click('#theater-open');
    await page.waitForSelector('#theater-view:not([hidden])');
    await page.waitForFunction(() => document.querySelector('#th-code').textContent.includes('escalation-rules'), null, { timeout: 15000 });
    await page.click('#th-run-all');
    await page.waitForFunction(() => document.querySelector('#th-chip-5').className.includes('done'), null, { timeout: 180000 });
  }, 2600);

  await act('3 Aura 对比实证面板', async () => {
    await page.click('#th-close');
    await page.click('#open-drawer');
    await page.click('#drawer-nav button[data-view="compare"]');
    await page.waitForSelector('#compare-cards .compare-card');
    await page.waitForFunction(() => {
      const n = document.querySelector('#compare-msg');
      return n && !n.textContent.includes('读取中');
    }, null, { timeout: 15000 });
  }, 2600);

  if (errors.length) throw new Error('browser console errors: ' + JSON.stringify(errors));
  const video = page.video();
  const final = path.join(OUT, 'aura-stage4-demo.webm');
  await context.close();
  const raw = await video.path();
  fs.renameSync(raw, final);
  console.log('video ' + final);
  console.log('bytes ' + fs.statSync(final).size);
} catch (err) {
  console.error('record-demo failed: ' + (err && err.stack ? err.stack : err));
  await context.close().catch(() => {});
  process.exitCode = 1;
} finally {
  await browser.close();
}
