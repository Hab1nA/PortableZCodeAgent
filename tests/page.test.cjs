// Playwright 页面测试：移动端/桌面端布局、OSC52、文本视图、BEL 振动、
// 自动重连、强制接管按钮。使用 tests/run-page-tests.sh 启动的隔离 ttyd。
"use strict";

const assert = require("node:assert");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { firefox } = require(path.join(__dirname, "..", "app", "node_modules", "playwright-core"));

const base = process.argv[2];
const uploadDir = process.argv[3];
if (!base) {
  console.error("usage: page.test.cjs <base-url> [upload-dir]");
  process.exit(2);
}

const errors = [];
function watch(page, label) {
  page.on("pageerror", (err) => errors.push(`${label}: ${err.message}`));
  page.on("console", (msg) => {
    if (msg.type() === "error") console.error(`[console:${label}] ${msg.text()}`);
  });
}

async function waitForTerm(page) {
  await page.waitForFunction(
    () => window.term && window.term.buffer && window.term.buffer.active,
    null,
    { timeout: 15000 },
  );
}

async function screenText(page) {
  return page.evaluate(() => {
    const t = window.term;
    const b = t.buffer.active;
    const lines = [];
    for (let y = 0; y < t.rows; y++) {
      const line = b.getLine(b.baseY + y);
      if (line) lines.push(line.translateToString(true));
    }
    return lines.join("\n");
  });
}

async function waitForScreen(page, needle) {
  await page.waitForFunction(
    (text) => {
      const t = window.term;
      if (!t || !t.buffer || !t.buffer.active) return false;
      const b = t.buffer.active;
      for (let y = 0; y < t.rows; y++) {
        const line = b.getLine(b.baseY + y);
        if (line && line.translateToString(true).includes(text)) return true;
      }
      return false;
    },
    needle,
    { timeout: 15000 },
  );
}

async function closeTextView(page) {
  if (await page.locator("#pa-tv").isVisible()) {
    await page.click("#pa-tv-done");
    await page.waitForSelector("#pa-tv", { state: "hidden" });
  }
}

(async () => {
  const browser = await firefox.launch({ headless: true });

  // ---- 移动端 ----
  const mobile = await browser.newContext({
    viewport: { width: 390, height: 844 },
    hasTouch: true,
  });
  const page = await mobile.newPage();
  watch(page, "mobile");
  await page.addInitScript(() => {
    const stub = function () {
      window.__vibrated = (window.__vibrated || 0) + 1;
      return true;
    };
    try {
      Object.defineProperty(navigator, "vibrate", { configurable: true, value: stub });
    } catch (e) {}
    try {
      Object.defineProperty(Navigator.prototype, "vibrate", { configurable: true, value: stub });
    } catch (e) {}
  });

  await page.goto(base, { waitUntil: "domcontentloaded" });
  await waitForTerm(page);
  await waitForScreen(page, "HELLO-PAGE-LINE-1");
  console.log("[page] mobile terminal connected");

  // OSC 52 -> 文本视图自动弹出
  await page.waitForSelector("#pa-tv:not([hidden])", { timeout: 8000 });
  const oscText = await page.textContent("#pa-tv-body");
  assert(oscText.includes("COPY-ME-123"), `OSC52 body mismatch: ${oscText}`);
  assert.equal(await page.textContent("#pa-tv-title"), "剪贴板内容");
  console.log("[page] OSC52 opens text view");
  await closeTextView(page);

  // 移动端按键条可见，“选择”打开当前屏幕文本。
  // 该按钮监听 pointerdown（为了保持软键盘焦点），用 tap 而不是 click。
  const vkDisplay = await page.evaluate(
    () => getComputedStyle(document.querySelector(".vk")).display,
  );
  assert.equal(vkDisplay, "flex", `virtual key bar display=${vkDisplay}`);
  await page.tap('.vk [data-a="text"]');
  await page.waitForSelector("#pa-tv:not([hidden])");
  const snapText = await page.textContent("#pa-tv-body");
  assert(snapText.includes("HELLO-PAGE-LINE-1"), `snapshot missing terminal text: ${snapText}`);
  assert.equal(await page.textContent("#pa-tv-title"), "屏幕文本");
  console.log("[page] mobile text view works");
  await closeTextView(page);

  // BEL -> navigator.vibrate
  await page.evaluate(() => window.term.write("\x07"));
  await page.waitForFunction(() => (window.__vibrated || 0) >= 1, null, { timeout: 3000 });
  console.log("[page] bell triggers vibration");

  // 文件上传：隐藏 input + 服务端保存 + 路径插入 TUI
  const uploadButton = page.locator('.vk [data-a="file"]');
  assert.equal(await uploadButton.count(), 1, "mobile upload button missing");
  await page.evaluate(() => {
    const svc = window.term._core.coreService;
    const orig = svc.triggerDataEvent.bind(svc);
    window.__inserted = [];
    svc.triggerDataEvent = function (data, addToBuffer) {
      window.__inserted.push(String(data));
      return orig(data, addToBuffer);
    };
  });
  const sampleDir = fs.mkdtempSync(path.join(os.tmpdir(), "pa-page-upload-"));
  const samplePath = path.join(sampleDir, "sample.txt");
  fs.writeFileSync(samplePath, "hello upload\n");
  await page.setInputFiles("#pa-upload-input", samplePath);
  await page.waitForFunction(
    () => {
      const el = document.getElementById("pa-upload-status");
      return !!(el && el.style.display !== "none" && /已插入路径|已上传/.test(el.textContent || ""));
    },
    null,
    { timeout: 10000 },
  );
  assert(uploadDir, "upload dir argument missing");
  const saved = fs.readdirSync(uploadDir).filter((name) => name.endsWith("sample.txt"));
  assert(saved.length === 1, `uploaded file not found in ${uploadDir}`);
  assert.strictEqual(fs.readFileSync(path.join(uploadDir, saved[0]), "utf8"), "hello upload\n");
  await page.waitForFunction(
    () => (window.__inserted || []).some((s) => s.includes("sample.txt")),
    null,
    { timeout: 3000 },
  );
  console.log("[page] file upload works and path is inserted");
  fs.rmSync(sampleDir, { recursive: true, force: true });

  // 占用遮罩 + 接管按钮（拦截 fetch，不触发真实接管）
  await page.evaluate(() => {
    window.__takeoverUrl = "";
    window.fetch = (url) => {
      window.__takeoverUrl = String(url);
      return Promise.resolve(new Response("", { status: 404 }));
    };
    window.__sock = { error: true };
  });
  await page.waitForSelector("#vk-busy-takeover", { timeout: 6000 });
  await page.click("#vk-busy-takeover");
  await page.waitForFunction(() => window.__takeoverUrl.length > 0, null, { timeout: 3000 });
  const takeoverUrl = await page.evaluate(() => window.__takeoverUrl);
  const token = await page.getAttribute("meta[name=pa-control-token]", "content");
  assert(token && token.length >= 32, "takeover token meta missing");
  assert(
    takeoverUrl.includes(`/__pa_takeover_${token}`),
    `takeover URL mismatch: ${takeoverUrl}`,
  );
  console.log("[page] takeover button requests magic path");
  await page.close();
  await mobile.close();

  // ---- 桌面端 ----
  const desktop = await browser.newContext({
    viewport: { width: 1280, height: 800 },
  });
  const dpage = await desktop.newPage();
  watch(dpage, "desktop");
  await dpage.goto(base, { waitUntil: "domcontentloaded" });
  await waitForTerm(dpage);
  await waitForScreen(dpage, "HELLO-PAGE-LINE-1");
  await dpage.waitForSelector("#pa-tv:not([hidden])", { timeout: 8000 });
  await closeTextView(dpage);

  const fabDisplay = await dpage.evaluate(
    () => getComputedStyle(document.getElementById("pa-tv-fab")).display,
  );
  assert.notEqual(fabDisplay, "none", `desktop text button display=${fabDisplay}`);
  const uploadFabDisplay = await dpage.evaluate(
    () => getComputedStyle(document.getElementById("pa-upload-fab")).display,
  );
  assert.notEqual(uploadFabDisplay, "none", "desktop upload button hidden");
  await dpage.click("#pa-tv-fab");
  await dpage.waitForSelector("#pa-tv:not([hidden])");
  assert((await dpage.textContent("#pa-tv-body")).includes("HELLO-PAGE-LINE-1"));
  console.log("[page] desktop text view works");
  await closeTextView(dpage);

  // 自动重连：模拟“曾经连上、现在断开”，触发一次 reload
  const nav = dpage.waitForNavigation({ waitUntil: "domcontentloaded", timeout: 8000 });
  const scheduled = await dpage.evaluate(() => {
    window.__sock = { opened: true, closed: true };
    return window.__paMaybeReconnect("test");
  });
  assert.equal(scheduled, true, "auto reconnect was not scheduled");
  await nav;
  await waitForTerm(dpage);
  console.log("[page] auto reconnect reloads once");
  await dpage.close();
  await desktop.close();

  await browser.close();

  if (errors.length) {
    console.error("page errors:", errors);
    process.exit(1);
  }
  console.log("[page] PASS");
})().catch((err) => {
  console.error("[page] FAIL:", err.stack || err.message);
  if (errors.length) console.error("page errors:", errors);
  process.exit(1);
});
