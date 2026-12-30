// The separate form-preserving switch applies to eligible values beyond keys.
const assert = require("node:assert/strict");
const fs = require("node:fs/promises");
const path = require("node:path");
const { test } = require("node:test");
const { chromium, webkit } = require("playwright");
const { reach, watchSettingsReads, settingsDrawn } = require("./reader.cjs");

const assets = path.resolve(__dirname, "../assets");
const words = {
  en: { name: "Keep other values' form", on: "On", off: "Off" },
  zh: { name: "保留其他值格式", on: "开启", off: "关闭" },
  "zh-TW": { name: "保留其他值格式", on: "開啟", off: "關閉" },
  ja: { name: "他の値の形式を保つ", on: "オン", off: "オフ" },
  de: { name: "Format anderer Werte beibehalten", on: "An", off: "Aus" },
};

function serve(lang, saved, settings) {
  const state = { agents: [], profiles: [], settings: { lang, theme: "light", redact: true, redactPersonal: false, redactWords: ["Nightjar"], ...settings } };
  return async (r) => {
    const url = new URL(r.request().url());
    const json = (data) => r.fulfill({ json: data });
    if (url.pathname === "/boot.js") return r.fulfill({ contentType: "text/javascript", body: "window.bootPrefs = " + JSON.stringify({ lang, theme: "light", web: true }) + ";" });
    if (url.pathname === "/wails/runtime.js") return r.fulfill({ contentType: "text/javascript", body: "export const Window = {};" });
    if (url.pathname === "/api/state") return json(state);
    if (url.pathname === "/api/settings") {
      if (r.request().method() === "POST") {
        state.settings = JSON.parse(r.request().postData());
        saved.push(state.settings);
      }
      return json(state.settings);
    }
    if (url.pathname === "/api/groups") return json({ models: [], groups: [], pools: [] });
    if (url.pathname === "/api/providers") return json({ providers: [], presets: [], excluded: [], gateway: { running: true, window: true, url: "http://127.0.0.1:3999" } });
    if (url.pathname.startsWith("/api/")) return json({});
    const file = path.join(assets, url.pathname === "/" ? "index.html" : url.pathname);
    const contentType = { ".html": "text/html", ".js": "text/javascript", ".css": "text/css", ".svg": "image/svg+xml", ".png": "image/png" }[path.extname(file)];
    await r.fulfill({ body: await fs.readFile(file), contentType });
  };
}

async function open(engine, lang, width, saved, settings) {
  const browser = await (engine === "webkit" ? webkit.launch() : chromium.launch({ channel: "chromium" }));
  const page = await (await browser.newContext({ viewport: { width, height: 1400 } })).newPage();
  page.setDefaultTimeout(5000);
  page.setDefaultNavigationTimeout(60000);
  const errors = [];
  page.on("pageerror", (e) => errors.push(e.message));
  await page.route("**/*", serve(lang, saved, settings));
  await watchSettingsReads(page);
  await page.goto("http://magpie.test/?view=settings&tab=privacy");
  await page.locator("#redactList .row").first().waitFor();
  await settingsDrawn(page);
  return { browser, page, errors };
}

for (const engine of (process.env.BROWSER ? [process.env.BROWSER] : ["chromium", "webkit"])) {
  for (const [lang, w] of Object.entries(words)) {
    for (const width of [1100, 640]) {
      test(engine + " " + lang + " " + width + "px: other values can keep their form", async (t) => {
        const saved = [];
        const { browser, page, errors } = await open(engine, lang, width, saved, {});
        t.after(() => browser.close());
        const row = page.locator("#redactShapeValuesRow");
        await reach(page, row);
        const state = await row.evaluate((r) => ({
          name: r.querySelector(".name").textContent,
          on: r.querySelector(".segs .opt.on")?.textContent,
          afterPersonal: r.previousElementSibling?.querySelector(".name")?.textContent === t("Mask personal data"),
          overflow: document.documentElement.scrollWidth > document.documentElement.clientWidth,
        }));
        assert.equal(state.name, w.name);
        assert.equal(state.on, w.off, "off by default");
        assert(state.afterPersonal);
        assert.equal(state.overflow, false);

        await row.locator(".segs .opt", { hasText: w.on }).click();
        await page.waitForFunction(() => document.querySelector("#redactShapeValuesRow .segs .opt.on")?.textContent === t("On"));
        assert.equal(saved.length, 1);
        assert.equal(saved[0].redactShapeValues, true);
        assert.notEqual(saved[0].redactShape, true, "the key-only switch stays off");
        assert.deepEqual(saved[0].redactWords, ["Nightjar"]);

        const personal = page.locator("#redactPersonalRow");
        await reach(page, personal);
        await personal.locator(".segs .opt", { hasText: w.on }).click();
        await page.waitForFunction(() => document.querySelector("#redactShapeValuesRow .segs .opt.on")?.textContent === t("On"));
        assert.equal(saved.length, 2);
        assert.equal(saved[1].redactPersonal, true);
        assert.equal(saved[1].redactShapeValues, true, "a later setting save keeps it");
        assert.deepEqual(errors, []);
      });
    }
  }
  test(engine + ": row is hidden when no sensitive values are masked", async (t) => {
    const { browser, page, errors } = await open(engine, "en", 1100, [], { redact: false, redactPersonal: false });
    t.after(() => browser.close());
    assert.equal(await page.locator("#redactShapeValuesRow").count(), 0);
    assert.deepEqual(errors, []);
  });
}
