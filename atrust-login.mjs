// atrust-login.mjs — 用无头 Chrome 走一遍 aTrust 门户登录页
//
// 由 atrust-relogin.sh 调用，不单独使用。
// 登录页自己负责：密码 RSA 加密 -> POST /passport/v1/auth/psw ->
//   取 sidTicket -> 调本地 agent /v1/service/start 拉起隧道。
// 本脚本只做填表、点选验证码和判定，不保存、不打印密码。
//
// 验证码：服务端返回 graphCheckCodeEnable 时，弹窗里是「按顺序点字母」的
// 点选验证码。图片交给第三方打码接口（图鉴 ttshitu，typeid=20 点选3坐标），
// 拿到 x,y|x,y|x,y 后在图片元素上依次点击，组件会自己重新提交。
//
// 环境变量：
//   ATRUST_USER          用户名（必填）
//   ATRUST_PASS_FILE     密码文件（必填，一行）
//   ATRUST_URL           登录页
//   ATRUST_TIMEOUT       等待秒数，默认 90
//   ATRUST_TT_FILE       打码服务凭据：第 1 行用户名，第 2 行密码
//   ATRUST_CAPTCHA_TRIES 验证码最多尝试次数，默认 3
//   ATRUST_KEEPALIVE     1=保活模式：会话还活着就只刷一次，不登录
//   ATRUST_PROFILE       Chrome profile 目录，默认 ~/.cache/atrust-relogin/chrome
//
// 退出码：0 已登录并拉起隧道；1 密码被拒；2 打码凭据/服务不可用；
//         3 验证码未解出；4 超时；5 页面结构变化
import { chromium } from 'playwright';
import { readFileSync } from 'node:fs';
import { homedir } from 'node:os';

const user = process.env.ATRUST_USER;
const passFile = process.env.ATRUST_PASS_FILE;
const url = process.env.ATRUST_URL || 'https://vpn.csu.edu.cn/portal/#/login';
const timeoutMs = Number(process.env.ATRUST_TIMEOUT || 90) * 1000;
const ttFile = process.env.ATRUST_TT_FILE || '';
const captchaTries = Number(process.env.ATRUST_CAPTCHA_TRIES || 3);

if (!user || !passFile) {
  console.error('missing ATRUST_USER or ATRUST_PASS_FILE');
  process.exit(5);
}

const password = readFileSync(passFile, 'utf8').replace(/\r?\n$/, '');

let ttUser = '';
let ttPass = '';
if (ttFile) {
  try {
    const lines = readFileSync(ttFile, 'utf8').split(/\r?\n/);
    ttUser = (lines[0] || '').trim();
    ttPass = (lines[1] || '').trim();
  } catch { /* 没配置就当没有 */ }
}

// 持久化 profile：登录拿到的 sid 要在下一次（保活/重登）里还能用
const profileDir = process.env.ATRUST_PROFILE || `${homedir()}/.cache/atrust-relogin/chrome`;
const keepalive = process.env.ATRUST_KEEPALIVE === '1';
const context = await chromium.launchPersistentContext(profileDir, {
  headless: true,
  channel: 'chrome',
  args: ['--ignore-certificate-errors'],
  ignoreHTTPSErrors: true,
});
const page = context.pages()[0] || (await context.newPage());

let authResult = null;   // 最近一次 /passport/v1/auth/psw 的响应
let authSeq = 0;         // 响应序号，用于等待“新的一次”
let started = null;      // 本地 /v1/service/start 的响应

page.on('response', async (res) => {
  const req = res.request();
  if (req.method() !== 'POST') return;
  try {
    if (res.url().includes('/passport/v1/auth/psw')) {
      authResult = await res.json();
      authSeq += 1;
    }
    if (res.url().includes('/v1/service/start')) started = await res.json();
  } catch {
    // 非 JSON（例如被本地 agent 重置）保持原值，交给超时判定
  }
});

const die = async (code, msg) => {
  console.error(msg);
  await context.close().catch(() => {});
  process.exit(code);
};

const waitFor = async (fn, ms, step = 500) => {
  const end = Date.now() + ms;
  while (Date.now() < end) {
    if (await fn()) return true;
    await page.waitForTimeout(step);
  }
  return false;
};

// 登录页 / 已登录页的判定：#password 只在登录表单里；登录后 SPA 落在 app_center
async function waitLoginState(ms) {
  const end = Date.now() + ms;
  while (Date.now() < end) {
    const url = page.url();
    if (url.includes('#/app_center') || url.includes('#/appCenter')) return 'online';
    if ((await page.locator('#password').count().catch(() => 0)) > 0) return 'login';
    await page.waitForTimeout(500);
  }
  return 'unknown';
}

// 调图鉴打码：图片 base64 -> "x,y|x,y|x,y"（原图像素，按点击顺序）
async function solveWithTtshitu(imageB64) {
  if (!ttUser || !ttPass) return null;
  const body = JSON.stringify({
    username: ttUser,
    password: ttPass,
    typeid: '20',
    image: imageB64,
  });
  const res = await fetch('https://api.ttshitu.com/predict', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json;charset=UTF-8' },
    body,
  });
  const json = await res.json().catch(() => null);
  if (!json || json.success !== true) {
    console.error(`ttshitu: ${json?.message || 'bad response'}`);
    return null;
  }
  const points = String(json.data?.result || '')
    .split('|')
    .map((p) => p.split(',').map(Number))
    .filter((p) => p.length === 2 && p.every(Number.isFinite));
  if (points.length !== 3) {
    console.error(`ttshitu: unexpected result ${JSON.stringify(json.data?.result)}`);
    return null;
  }
  return points;
}

// 读取弹窗里的验证码图片：必须是新图（src 与上一轮不同）且加载完成。
// 答错后组件会换一张图；不等换图就读，会拿旧图坐标点新图，连着错。
async function readCaptchaImage(prevSrc) {
  const end = Date.now() + 15000;
  while (Date.now() < end) {
    const r = await page.evaluate((prev) => {
      const el = document.querySelector('img.graphcode-check--img');
      if (!el || !el.complete || !el.naturalWidth) return null;
      if (prev && el.src === prev) return null;
      const c = document.createElement('canvas');
      c.width = el.naturalWidth;
      c.height = el.naturalHeight;
      c.getContext('2d').drawImage(el, 0, 0);
      return { src: el.src, b64: c.toDataURL('image/jpeg', 0.95).split(',')[1] || '' };
    }, prevSrc || '');
    if (r && r.b64) return r;
    await page.waitForTimeout(300);
  }
  return null;
}

async function clickCaptcha(points) {
  const img = page.locator('img.graphcode-check--img').first();
  const box = await img.boundingBox();
  if (!box) return false;
  const nat = await img.evaluate((el) => [el.naturalWidth, el.naturalHeight]);
  for (const [x, y] of points) {
    const px = box.x + (x * box.width) / nat[0];
    const py = box.y + (y * box.height) / nat[1];
    await page.mouse.click(px, py);
    await page.waitForTimeout(150);
  }
  return true;
}

try {
  await page.goto(url, { waitUntil: 'domcontentloaded', timeout: 30000 });
  // SPA 的点击处理器要等 chunk 加载完才绑定；networkidle 有超时也继续
  await page.waitForLoadState('networkidle', { timeout: 20000 }).catch(() => {});
} catch (e) {
  await die(4, `goto failed: ${e.message}`);
}

// 保活模式：先看持久化 profile 里的门户会话还活着没。
// 活着就只是这次页面加载本身完成了续期；死了才走完整登录。
if (keepalive) {
  try {
    await page.goto('https://vpn.csu.edu.cn/portal/', { waitUntil: 'domcontentloaded', timeout: 30000 });
    await page.waitForLoadState('networkidle', { timeout: 15000 }).catch(() => {});
  } catch (e) {
    await die(4, `keepalive goto failed: ${e.message}`);
  }
  const state = await waitLoginState(12000);
  if (state !== 'login') {
    console.log(`keepalive ok (${state})`);
    await context.close().catch(() => {});
    process.exit(0);
  }
  console.error('keepalive: portal session gone, logging in again');
}

// 用 #password 锚定登录表单：app_center 页也有一个 ix-input-inner 搜索框，
// 只看类名会把搜索框当成账号框。账号框没有 type 属性，不能用 input[type=text]。
const pwField = page.locator('#password');
const gotForm = await pwField
  .waitFor({ state: 'visible', timeout: 20000 })
  .then(() => true)
  .catch(() => false);
if (!gotForm) {
  if ((await waitLoginState(2000)) === 'online') {
    console.log('already online (local client session)');
    await context.close().catch(() => {});
    process.exit(0);
  }
  await die(5, 'login form not found (#password)');
}
// 输入框可见不代表 Vue 已绑定；过早 fill 只会改 DOM，模型仍是空，提交被静默丢弃
await page.waitForTimeout(1200);
const userInput = page.locator('input.ix-input-inner:not([type=password])').first();
await userInput.fill(user).catch(() => {});
await pwField.fill(password);

// 条款勾选框（存在才勾）
const agree = page.locator('input[type=checkbox]').first();
if (await agree.count()) {
  try { await agree.check({ timeout: 1500 }); } catch { /* 已勾选或非必填 */ }
}

const button = page.getByRole('button', { name: /Log In|登录/i }).first();
if (!(await button.count())) await die(5, 'login button not found');
await page.waitForTimeout(1000);
const clickedAt = Date.now();
await button.click();

// 等第一次认证响应；5 秒没有就补点一次（前端水合吃点击的老问题）
await waitFor(async () => {
  if (authSeq > 0) return true;
  if (Date.now() - clickedAt > 5000) {
    await button.click({ timeout: 3000 }).catch(() => {});
  }
  return false;
}, timeoutMs);

if (authSeq === 0) await die(4, 'no auth response (timeout)');

if (authResult.code !== 0) {
  // 不是验证码门：直接报服务端原因
  const needCaptcha = Boolean(authResult.data?.graphCheckCodeEnable);
  if (!needCaptcha) {
    await die(1, `auth rejected: ${authResult.message || 'code ' + authResult.code}`);
  }
  if (!ttUser || !ttPass) {
    await die(2, `captcha required but ${ttFile || 'ttshitu credentials'} missing`);
  }

  let solved = false;
  let lastSrc = '';
  for (let attempt = 1; attempt <= captchaTries; attempt += 1) {
    const cap = await readCaptchaImage(lastSrc);
    if (!cap) await die(5, 'captcha image not found');
    lastSrc = cap.src;

    const points = await solveWithTtshitu(cap.b64);
    if (!points) await die(2, `captcha solve failed (attempt ${attempt})`);

    const before = authSeq;
    await clickCaptcha(points);

    // 组件点满 3 个坐标后自动重新提交，等新响应
    const got = await waitFor(async () => authSeq > before, 20000);
    if (!got) continue;

    if (authResult.code === 0) { solved = true; break; }

    const again = Boolean(authResult.data?.graphCheckCodeEnable);
    if (!again) {
      await die(1, `auth rejected: ${authResult.message || 'code ' + authResult.code}`);
    }
    // 验证码错误：弹窗会刷新新图，继续下一轮
    await page.waitForTimeout(800);
  }
  if (!solved) await die(3, `captcha not solved after ${captchaTries} tries`);
}

// 认证通过后，登录页会自己调 /v1/service/start；再等最多 30 秒
const startDeadline = Date.now() + 30000;
while (!started && Date.now() < startDeadline) {
  await page.waitForTimeout(500);
}

if (!started) {
  await die(4, 'auth ok but /v1/service/start not observed');
}

// 0 = 成功；11119054 = 已经登录成功（CLIENT_ALREADY_LOGINED）也算成功
if (started.code !== 0 && started.code !== 11119054) {
  await die(1, `service start failed: ${started.code} ${started.message || ''}`.trim());
}

console.log('login ok');
await browser.close().catch(() => {});
process.exit(0);
