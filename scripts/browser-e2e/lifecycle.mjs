import { chromium } from 'playwright';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';

const BASE = process.env.CS_BASE || 'http://127.0.0.1:18096';
const TOKEN = process.env.CS_TOKEN || 'dev-token';
const SUP = process.env.CS_SUP_TOKEN || 'sup-token';
const ART = process.env.BROWSER_E2E_ARTIFACTS || '.browser-e2e';
fs.mkdirSync(ART, { recursive: true });
const CALL = 'call-dev-001';

async function api(method, p, body, token = TOKEN) {
  const res = await fetch(BASE + p, {
    method,
    headers: { Authorization: 'Bearer ' + token, 'Content-Type': 'application/json' },
    body: body === undefined ? undefined : JSON.stringify(body)
  });
  const data = await res.json().catch(() => ({}));
  return { ok: res.ok, status: res.status, data };
}

const browser = await chromium.launch();
const adminContext = await browser.newContext({ viewport: { width: 1440, height: 960 } });
await adminContext.tracing.start({ screenshots: true, snapshots: true });
await adminContext.addInitScript((t) => sessionStorage.setItem('cs-token', t), TOKEN);
const page = await adminContext.newPage();
const errors = [];
page.on('console', (m) => { if (m.type() === 'error') errors.push(m.text()); });
page.on('pageerror', (e) => errors.push(String(e)));
let stepNo = 0;
let failed = false;

async function step(name, fn) {
  stepNo += 1;
  const t0 = Date.now();
  try {
    await fn();
    console.log(`✓ ${name} (${Date.now() - t0} ms)`);
  } catch (err) {
    failed = true;
    try { await page.screenshot({ path: path.join(ART, `failure-${stepNo}.png`), fullPage: true }); } catch (e) {}
    await adminContext.tracing.stop({ path: path.join(ART, 'trace-admin.zip') }).catch(() => {});
    console.error(`✗ ${name} (${Date.now() - t0} ms)`);
    throw err;
  }
}

const supContext = await browser.newContext({ viewport: { width: 1440, height: 960 } });
await supContext.addInitScript((t) => sessionStorage.setItem('cs-token', t), SUP);
const supPage = await supContext.newPage();
const supHttpErrors = [];
supPage.on('response', (r) => { if (r.status() >= 400) supHttpErrors.push(r.status() + ' ' + r.url()); });
supPage.on('console', (m) => { if (m.type() === 'error') errors.push('sup: ' + m.text()); });
supPage.on('pageerror', (e) => errors.push('sup: ' + String(e)));

const demoContext = await browser.newContext({ viewport: { width: 1920, height: 1080 } });
await demoContext.addInitScript((t) => sessionStorage.setItem('cs-token', t), TOKEN);
const demoPage = await demoContext.newPage();
const demoHttpErrors = [];
const demoAuth = [];
demoPage.on('request', (r) => { if (r.url().includes('/api/v1/compare/')) demoAuth.push(r.headers()['authorization'] || ''); });
demoPage.on('response', (r) => { if (r.status() >= 400) demoHttpErrors.push(r.status() + ' ' + r.url()); });
demoPage.on('console', (m) => { if (m.type() === 'error') errors.push('demo: ' + m.text()); });
demoPage.on('pageerror', (e) => errors.push('demo: ' + String(e)));

const theaterContext = await browser.newContext({ viewport: { width: 1920, height: 1080 } });
await theaterContext.addInitScript((t) => sessionStorage.setItem('cs-token', t), TOKEN);
const theaterPage = await theaterContext.newPage();
theaterPage.on('console', (m) => { if (m.type() === 'error') errors.push('theater: ' + m.text()); });
theaterPage.on('pageerror', (e) => errors.push('theater: ' + String(e)));

try {
  await step('打开工作台并看到会话列表', async () => {
    await page.goto(BASE + '/', { waitUntil: 'networkidle' });
    await page.waitForSelector(`.session[data-call="${CALL}"]`);
    assert.equal(await page.$$eval('.session .cid', (ns, call) => ns.map((n) => n.textContent).includes(call), CALL), true);
  });

  await step('进入通话：转写、告警、当前建议', async () => {
    await page.click(`.session[data-call="${CALL}"]`);
    await page.waitForSelector('.line.alert-seg');
    await page.waitForSelector('#llm-suggestions .suggest.primary');
    assert.equal(await page.$$eval('.line', (ns) => ns.length > 1), true);
  });

  await step('展开建议知识溯源卡片', async () => {
    const primary = page.locator('#llm-suggestions .suggest.primary');
    const evidence = primary.locator('button', { hasText: '依据' });
    await evidence.click();
    await primary.locator('.ref').first().waitFor();
    const text = await primary.locator('.ref').first().textContent();
    assert.ok(text.includes('退款') || text.length > 5);
  });

  await step('键盘 Enter 采纳', async () => {
    await page.click('#llm-suggestions .suggest.primary .body');
    await page.keyboard.press('Enter');
    await page.waitForTimeout(600);
    const snap = await api('GET', `/api/v1/sessions/${CALL}`);
    assert.ok((snap.data.suggestions || []).some((s) => s.feedback === 'adopt'));
  });

  await step('键盘 E 改写后采纳', async () => {
    await page.keyboard.press('e');
    await page.waitForSelector('.edit-box textarea');
    await page.fill('.edit-box textarea', '先核对订单；退款审核通过后 1-3 个工作日原路退回。');
    await page.click('.edit-box .btn');
    await page.waitForTimeout(700);
    const snap = await api('GET', `/api/v1/sessions/${CALL}`);
    assert.ok((snap.data.suggestions || []).some((s) => s.feedback === 'edit' && s.final_text.includes('1-3')));
  });

  await step('新客户句实时到达并键盘 X 忽略', async () => {
    const now = Date.now();
    await api('POST', `/api/v1/sessions/${CALL}/segments`, {
      segment_index: 20, speaker: 'customer', text: '我还是不满意，要投诉到媒体。',
      start_ms: now, end_ms: now + 1000, is_final: true
    });
    await page.waitForTimeout(900);
    await page.keyboard.press('x');
    await page.waitForTimeout(700);
    const snap = await api('GET', `/api/v1/sessions/${CALL}`);
    assert.ok((snap.data.suggestions || []).some((s) => s.feedback === 'dismiss'));
  });

  await step('分阶段胶囊：规则 → 知识 → AI', async () => {
    await page.waitForSelector('#stage-line:not([hidden])', { timeout: 5000 });
    await page.waitForFunction(() => {
      const n = document.querySelector('#stage-total');
      return n && n.textContent.includes('累计');
    }, { timeout: 8000 });
    const text = await page.$eval('#stage-line', (n) => n.textContent);
    assert.ok(text.includes('规则'));
    assert.ok(text.includes('知识'));
    assert.ok(text.includes('AI'));
    await page.screenshot({ path: path.join(ART, 'stage.png'), fullPage: true });
  });

  await step('活规则：提案 → 影子回放 → 热生效 → 回滚', async () => {
    const pol = await api('GET', '/api/v1/policy');
    assert.equal(pol.status, 200);
    const cur = pol.data.active.version;
    let sx = pol.data.active.sexpr.replace(/\(version \d+\)/, `(version ${cur + 1})`);
    sx = sx.replace('  )\n  (risk', '    ("围堵" important auto #t)\n  )\n  (risk');
    const saved = await api('POST', '/api/v1/policy', { sexpr: sx, source: 'browser-e2e' });
    assert.equal(saved.status, 200, JSON.stringify(saved.data));
    const v = saved.data.version;
    const replay = await api('POST', `/api/v1/policy/versions/${v}/replay`, {});
    assert.equal(replay.status, 200);
    assert.equal(replay.data.writes, 0);
    const apply = await api('POST', `/api/v1/policy/versions/${v}/apply`, {});
    assert.equal(apply.status, 200);
    assert.ok(apply.data.latency_ms >= 0);
    const now = Date.now();
    const seg = await api('POST', `/api/v1/sessions/${CALL}/segments`, {
      segment_index: 30, speaker: 'customer', text: '他们准备围堵门店',
      start_ms: now, end_ms: now + 1000, is_final: true
    });
    assert.ok((seg.data.alerts || []).some((a) => a.word === '围堵'));
    const roll = await api('POST', `/api/v1/policy/versions/${cur}/rollback`, {});
    assert.equal(roll.status, 200);
    const seg2 = await api('POST', `/api/v1/sessions/${CALL}/segments`, {
      segment_index: 31, speaker: 'customer', text: '继续围堵',
      start_ms: now + 2000, end_ms: now + 3000, is_final: true
    });
    assert.ok(!(seg2.data.alerts || []).some((a) => a.word === '围堵'));
    await page.click('#open-drawer');
    await page.click('#drawer-nav button[data-view="compare"]');
    await page.waitForSelector('#compare-policy table');
    await page.screenshot({ path: path.join(ART, 'policy.png'), fullPage: true });
    await page.click('#close-drawer');
  });

  await step('同会话连发 3 句只保留最新 AI 建议', async () => {
    const call = 'call-debounce-' + Date.now();
    await api('POST', '/api/v1/sessions', { call_id: call, agent_id: 'agent', started_at_ms: Date.now() });
    const base = Date.now();
    for (let i = 0; i < 3; i += 1) {
      await api('POST', `/api/v1/sessions/${call}/segments`, {
        segment_index: i, speaker: 'customer', text: `第 ${i} 句：退款安装投诉`,
        start_ms: base + i * 1000, end_ms: base + i * 1000 + 800, is_final: true
      });
    }
    let last = -1;
    for (let i = 0; i < 150; i += 1) {
      const snap = await api('GET', `/api/v1/sessions/${call}`);
      const sugs = snap.data.suggestions || [];
      last = sugs.length ? sugs[0].segment_index : -1;
      if (last === 2) break;
      await page.waitForTimeout(200);
    }
    if (last !== 2) {
      const st = await api('GET', '/api/v1/pipeline/stats');
      const bad = await api('GET', `/api/v1/sessions/${call}`);
      throw new Error(`latest suggestion should be segment 2 (got ${last}) stats=${JSON.stringify(st.data)} sugs=${JSON.stringify((bad.data.suggestions || []).map((x) => x.segment_index))}`);
    }
    const snap = await api('GET', `/api/v1/sessions/${call}`);
    assert.equal((snap.data.suggestions || []).filter((x) => x.segment_index === 1).length, 0);
  });

  await step('主管台：风险事件、提示、升级与质检', async () => {
    await api('POST', '/api/v1/risk/rules', {
      rule_key: 'agent_timeout', kind: 'agent_timeout', threshold: 0, level: 'important', enabled: true
    });
    await api('POST', '/api/v1/sessions', { call_id: 'call-browser-active', agent_id: 'agent', started_at_ms: Date.now() });
    const now = Date.now();
    await api('POST', '/api/v1/sessions/call-browser-active/segments', {
      segment_index: 0, speaker: 'customer', text: '我要投诉，请马上处理',
      start_ms: now, end_ms: now + 1000, is_final: true
    });
    await supPage.goto(BASE + '/', { waitUntil: 'networkidle' });
    await supPage.click('#open-drawer');
    await supPage.click('#drawer-nav button[data-view="supervisor"]');
    await supPage.waitForSelector('#supervisor-sessions .risk-card');
    await supPage.waitForSelector('#risk-events .risk-card');
    await supPage.waitForSelector('#qa-reports .risk-card');
    const prompts = ['请先安抚客户，再升级处理。', 'sup', '浏览器回归：客户要求主管介入'];
    supPage.on('dialog', async (d) => { await d.accept(prompts.shift() || ''); });
    const card = supPage.locator('#supervisor-sessions .risk-card').filter({ hasText: CALL }).first();
    await card.getByRole('button', { name: '发送提示' }).click();
    await supPage.waitForTimeout(400);
    const esc = await api('POST', `/api/v1/tickets/${CALL}/escalate`, { to_agent: 'sup', reason: '浏览器回归升级' }, SUP);
    assert.equal(esc.status, 200);
    const reports = await api('GET', '/api/v1/qa/reports', undefined, SUP);
    assert.ok((reports.data.reports || []).length >= 1);
    await supPage.screenshot({ path: path.join(ART, 'supervisor.png'), fullPage: true });
  });

  await step('主管提示横幅到达坐席页', async () => {
    await page.waitForSelector('#coach-banner:not([hidden])', { timeout: 5000 });
    const text = await page.$eval('#coach-text', (n) => n.textContent);
    assert.ok(text.includes('安抚'));
    await supPage.close();
  });

  await step('补必填 → 结束通话 → 确认工单', async () => {
    const t = await api('GET', `/api/v1/tickets/${CALL}`);
    for (const key of t.data.missing_required || []) {
      const field = (t.data.fields || []).find((f) => f.field_key === key);
      const value = field && (field.enum_values || []).length ? field.enum_values[0] : '浏览器回归';
      const r = await api('POST', `/api/v1/tickets/${CALL}/fields`, { field_key: key, value });
      assert.equal(r.status, 200, `ticket field ${key}`);
    }
    const ended = await api('POST', `/api/v1/sessions/${CALL}/end`, { ended_at_ms: Date.now() });
    assert.equal(ended.status, 200, 'end: ' + JSON.stringify(ended.data));
    await page.waitForFunction(() => document.querySelector('#call-state').textContent.includes('已结束'), { timeout: 5000 });
    for (let i = 0; i < 20; i += 1) {
      const t2 = await api('GET', `/api/v1/tickets/${CALL}`);
      if (t2.data.state === 'ready') break;
      await page.waitForTimeout(150);
    }
    await page.getByRole('button', { name: '确认工单' }).click();
    await page.waitForTimeout(800);
    const done = await api('GET', `/api/v1/tickets/${CALL}`);
    assert.equal(done.data.state, 'confirmed');
  });

  await step('通话结束后生成质检报告', async () => {
    const report = await api('GET', `/api/v1/qa/reports/${CALL}`, undefined, SUP);
    assert.equal(report.status, 200);
    assert.equal((report.data.items || []).length, 4);
    assert.ok(report.data.score >= 0 && report.data.score <= 100);
  });

  await step('知识库导入 → 编辑 → 回滚', async () => {
    await page.click('#open-drawer');
    await page.click('#drawer-nav button[data-view="knowledge"]');
    await page.fill('#kb-import-text', '# 浏览器回归知识\n\n## 说明\n\n这条知识由浏览器回归写入，用于验证导入、编辑与回滚。');
    await page.fill('#kb-import-title', '浏览器回归知识');
    await page.click('#kb-preview');
    await page.waitForSelector('#kb-import-preview .preview-item');
    await page.click('#kb-ingest');
    await page.waitForFunction(() => [...document.querySelectorAll('#kb-doc-list .doc-item')].some((n) => n.textContent.includes('浏览器回归知识')));
    await page.click('#kb-doc-list .doc-item:has-text("浏览器回归知识")');
    await page.waitForSelector('#kb-editor:not([hidden])');
    await page.fill('#kb-edit-content', '浏览器回归编辑后的正文。');
    await page.click('#kb-save');
    await page.waitForSelector('#kb-version-list .version-row:has-text("v2")');
    await page.click('#kb-version-list .version-row:has-text("v1") button');
    await page.waitForSelector('#kb-version-list .version-row:has-text("v3")');
    assert.ok((await page.$eval('#kb-edit-content', (n) => n.value)).includes('浏览器回归写入'));
  });

  await step('运营看板渲染', async () => {
    await page.click('#drawer-nav button[data-view="ops"]');
    await page.waitForSelector('#ops-cards .chip');
    await page.waitForSelector('#ops-chart rect');
    await page.screenshot({ path: path.join(ART, 'ops.png'), fullPage: true });
    assert.ok((await page.$$eval('#ops-chart rect', (ns) => ns.length)) >= 5);
  });

  await step('Aura 对比面板：实测延迟、策略版本与回放', async () => {
    await page.click('#drawer-nav button[data-view="compare"]');
    await page.waitForSelector('#compare-cards .compare-card');
    await page.waitForFunction(() => {
      const n = document.querySelector('#compare-msg');
      return n && !n.textContent.includes('读取中');
    }, { timeout: 5000 });
    assert.ok((await page.$$eval('#compare-cards .compare-card', (ns) => ns.length)) >= 6);
    const policy = await page.$eval('#compare-policy', (n) => n.textContent);
    assert.ok(policy.includes('活动版本'));
    await page.screenshot({ path: path.join(ART, 'aura-compare.png'), fullPage: true });
  });

  await step('同屏对比演示：真实双路径 1080p 布局', async () => {
    await demoPage.goto(BASE + '/', { waitUntil: 'networkidle' });
    await demoPage.waitForSelector('#demo-open:not([hidden])', { timeout: 10000 });
    await demoPage.click('#demo-open');
    await demoPage.waitForSelector('#demo-view:not([hidden])');
    await demoPage.click('#demo-start');
    try {
      await demoPage.waitForFunction(() => {
        const n = document.querySelector('#demo-msg');
        return n && n.textContent.includes('完成');
      }, null, { timeout: 180000 });
    } catch (err) {
      const state = await demoPage.evaluate(() => {
        const msg = document.querySelector('#demo-msg');
        const foot = document.querySelector('#demo-foot');
        return { msg: msg && msg.textContent, foot: foot && foot.textContent,
                 stale: document.querySelector('#demo-stale') && document.querySelector('#demo-stale').textContent,
                 tokenInput: document.querySelector('#token') && document.querySelector('#token').value,
                 stored: sessionStorage.getItem('cs-token') };
      }).catch(() => ({}));
      await demoPage.screenshot({ path: path.join(ART, 'failure-demo.png'), fullPage: true }).catch(() => {});
      throw new Error(`demo timeout: ${JSON.stringify(state)} http=${JSON.stringify(demoHttpErrors)} auth=${JSON.stringify(demoAuth.slice(-6))} errors=${JSON.stringify(errors)}`);
    }
    const view = await demoPage.evaluate(() => ({
      syncRows: document.querySelectorAll('#demo-sync-steps .demo-row').length,
      auraRows: document.querySelectorAll('#demo-aura-steps .demo-row').length,
      sync: document.querySelector('#demo-metric-sync').textContent,
      aura: document.querySelector('#demo-metric-aura').textContent,
      ratio: document.querySelector('#demo-metric-ratio').textContent,
      res: document.querySelector('#demo-metric-res').textContent,
      ws: document.querySelector('#demo-metric-ws').textContent,
      stale: document.querySelector('#demo-stale').textContent,
      scrollH: document.querySelector('#demo-view').scrollHeight,
      clientH: document.querySelector('#demo-view').clientHeight
    }));
    assert.equal(view.syncRows, 5);
    assert.equal(view.auraRows, 5);
    assert.match(view.sync, /\d+ ms/);
    assert.match(view.aura, /\d+ ms/);
    assert.match(view.ratio, /×/);
    assert.ok(view.stale.includes('过期任务'));
    assert.ok(view.scrollH <= view.clientH + 2, `demo view scrolls: ${view.scrollH} > ${view.clientH}`);
    await demoPage.screenshot({ path: path.join(ART, 'demo-1920x1080.png'), fullPage: true });
  });

  await step('活规则演化剧场：提案 → 影子回放 → 热生效 → 实时命中 → 回滚', async () => {
    await theaterPage.goto(BASE + '/', { waitUntil: 'networkidle' });
    await theaterPage.waitForSelector('#theater-open:not([hidden])', { timeout: 10000 });
    await theaterPage.click('#theater-open');
    await theaterPage.waitForSelector('#theater-view:not([hidden])');
    await theaterPage.waitForFunction(() => document.querySelector('#th-code').textContent.includes('escalation-rules'), null, { timeout: 10000 });
    await theaterPage.click('#th-run-all');
    await theaterPage.waitForFunction(() => document.querySelector('#th-chip-5').className.includes('done'), null, { timeout: 120000 });
    const view = await theaterPage.evaluate(() => ({
      proposal: document.querySelector('#th-proposal-ver').textContent,
      replay: document.querySelector('#th-replay-added').textContent,
      apply: document.querySelector('#th-apply-ms').textContent,
      verify: document.querySelector('#th-verify-rule').textContent,
      rollback: document.querySelector('#th-rollback-ms').textContent,
      check: document.querySelector('#th-rollback-check').textContent,
      code: document.querySelector('#th-code').textContent,
      codeMsg: document.querySelector('#th-code-msg').textContent,
      scrollH: document.querySelector('#theater-view').scrollHeight,
      clientH: document.querySelector('#theater-view').clientHeight
    }));
    assert.match(view.proposal, /^v\d+$/);
    assert.match(view.replay, /\+\d+ \/ −\d+/);
    assert.match(view.apply, /\d+ ms/);
    assert.ok(view.verify.includes('typical-high-risk'));
    assert.match(view.rollback, /\d+ ms/);
    assert.ok(view.check.includes('恢复原状'));
    assert.ok(view.code.includes('typical-high-risk'));
    assert.ok(view.codeMsg.includes('Diff'));
    assert.ok(view.scrollH <= view.clientH + 2, `theater view scrolls: ${view.scrollH} > ${view.clientH}`);
    await theaterPage.screenshot({ path: path.join(ART, 'theater-1920x1080.png'), fullPage: true });
  });

  await step('无浏览器 console 错误', async () => {
    assert.deepEqual(errors, [], `sup500=${JSON.stringify(supHttpErrors)} demo401=${JSON.stringify(demoHttpErrors)}`);
  });

  await adminContext.tracing.stop();
  console.log(`browser-e2e: ok · artifacts ${ART}`);
} catch (err) {
  if (!failed) {
    try { await adminContext.tracing.stop({ path: path.join(ART, 'trace-admin.zip') }); } catch (e) {}
  }
  console.error('browser-e2e: FAILED');
  console.error(err && err.stack ? err.stack : err);
  process.exitCode = 1;
} finally {
  await demoContext.close().catch(() => {});
  await theaterContext.close().catch(() => {});
  await browser.close();
}
