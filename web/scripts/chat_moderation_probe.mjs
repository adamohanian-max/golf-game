// Chat moderation gate: Report + Block from the in-round chat log.
//
// Gates, against the real game.js in headless chromium (no Supabase needed:
// the chat_reports POST is intercepted):
//   - log rows carry Report/Block; bubbles stay pointer-events:none (swing safety)
//   - Report POSTs the right body + `Prefer: return=minimal`, marks "Reported"
//     once, never double-sends, and stays retryable when the server fails
//   - Block hides by uid (beats rename) or lowercased guest name, persists across
//     reload, and "Unblock all" restores; a non-blocked sender still shows
//   - chat text is HTML-escaped (no XSS through the log)
//
//   cd web && node scripts/chat_moderation_probe.mjs
import { spawn } from "node:child_process";
import { chromium } from "playwright";

const PORT = 8097;
const ROOT = new URL("../../", import.meta.url).pathname;
const BASE = `http://localhost:${PORT}/`;
const UID_A = "aaaaaaaa-0000-0000-0000-000000000001";
const UID_C = "cccccccc-0000-0000-0000-000000000003";

let fails = 0;
const check = (name, ok, measured) => {
  if (!ok) fails++;
  console.log(`${ok ? "PASS" : "FAIL"}  ${name}  [${JSON.stringify(measured)}]`);
};
const row = (id, user_id, player_name, body) =>
  ({ id, match_id: "m-probe", user_id, player_name, body, created_at: new Date(Date.now() + id).toISOString() });

async function main() {
  const server = spawn("python3", ["-m", "http.server", String(PORT)], { cwd: ROOT, stdio: "pipe" });
  await new Promise((r) => { server.stdout.on("data", () => r()); server.stderr.on("data", (b) => /Serving/.test(String(b)) && r()); setTimeout(r, 1500); });
  const browser = await chromium.launch();
  try {
    const page = await browser.newPage({ viewport: { width: 390, height: 844 } });
    const errors = [];
    page.on("pageerror", (e) => errors.push(String(e)));

    const posts = [];
    let reportStatus = 201;
    await page.route("**/rest/v1/chat_reports**", async (route) => {
      const req = route.request();
      posts.push({ body: req.postData(), headers: req.headers() });
      await route.fulfill({ status: reportStatus, body: "" });
    });

    const load = async () => {
      await page.goto(BASE, { waitUntil: "load" });
      await page.waitForFunction(() => !!window._chatDebug, null, { timeout: 20000 });
    };
    await load();
    await page.evaluate(() => { localStorage.removeItem("golf.chatBlocked"); localStorage.removeItem("golf.chatTermsOk"); });

    const inject = (rows) => page.evaluate((r) => window._chatDebug.inject(r), rows);
    const logIds = () => page.evaluate(() => window._chatDebug.log.map((m) => m.id));
    const blocked = () => page.evaluate(() => Object.keys(window._chatDebug.blocked));
    const bubbles = () => page.locator("#chat-stack .ch-b").count();
    const openLog = () => page.evaluate(() => window._chatDebug.openLog());
    const rowOf = (txt) => page.locator("#cl-list .cl-row", { hasText: txt });

    // 1
    await inject([row(101, UID_A, "Ace", "nice shot"), row(102, null, "Bee", "hi")]);
    await openLog();
    const nRows = await page.locator("#cl-list .cl-row").count();
    const nRep = await page.locator("#cl-list .cl-row .cl-report").count();
    const nBlk = await page.locator("#cl-list .cl-row .cl-block").count();
    check("1 two rows each with Report+Block", nRows === 2 && nRep === 2 && nBlk === 2, { nRows, nRep, nBlk });

    // 2
    const b2 = await bubbles();
    const pe = await page.evaluate(() => getComputedStyle(document.getElementById("chat-stack")).pointerEvents);
    check("2 bubble shown, #chat-stack pointer-events none", b2 >= 1 && pe === "none", { bubbles: b2, pe });

    // 3
    await rowOf("nice shot").locator(".cl-report").click();
    await page.waitForTimeout(300);
    let j = posts[0] ? JSON.parse(posts[0].body) : null;
    check("3a one POST with right body", posts.length === 1 && j && j.chat_id === 101 && j.reported_user_id === UID_A &&
      j.reported_name === "Ace" && j.body === "nice shot", { n: posts.length, j });
    const prefer = posts[0] && posts[0].headers["prefer"];
    check("3b Prefer return=minimal", /return=minimal/.test(prefer || ""), prefer);
    const st = await rowOf("nice shot").evaluate((el) => ({
      done: !!el.querySelector(".cl-done"), rep: !!el.querySelector(".cl-report"), txt: (el.querySelector(".cl-done") || {}).textContent }));
    // "Reported" is a non-button span, so it cannot be clicked: disabled by construction
    check("3c row shows Reported, no Report button", st.done && !st.rep && st.txt === "Reported", st);
    await rowOf("nice shot").locator(".cl-done").click({ force: true });
    await page.waitForTimeout(200);
    check("3d second click sends nothing", posts.length === 1, posts.length);

    // 4
    reportStatus = 500;
    await inject([row(109, UID_C, "Cat", "meow")]); // id 109
    await openLog();
    await rowOf("meow").locator(".cl-report").click();
    await page.waitForTimeout(400);
    const st4 = await rowOf("meow").evaluate((el) => ({ done: !!el.querySelector(".cl-done"), rep: !!el.querySelector(".cl-report") }));
    check("4 failed report stays reportable", posts.length === 2 && !st4.done && st4.rep, { posts: posts.length, ...st4 });
    reportStatus = 201;

    // 5
    await rowOf("hi").locator(".cl-block").click();
    const bee = await rowOf("hi").count();
    check("5a B rows gone, key n:bee", bee === 0 && (await blocked()).includes("n:bee"), { bee, blocked: await blocked() });
    const bb = await bubbles();
    await inject([row(103, null, "Bee", "again")]);
    check("5b blocked B not logged, no bubble", !(await logIds()).includes(103) && (await bubbles()) === bb, { ids: await logIds() });
    await inject([row(104, UID_A, "Ace", "control")]);
    check("5c control A shown", (await logIds()).includes(104), await logIds());

    // 6
    await openLog();
    await rowOf("control").locator(".cl-block").click();
    await inject([row(105, UID_A, "Renamed", "sneaky")]);
    check("6 uid block wins over rename", !(await logIds()).includes(105) && (await blocked()).includes("u:" + UID_A), { blocked: await blocked() });

    // 7
    await load();
    await inject([row(106, null, "Bee", "back")]);
    check("7 block persists across reload", !(await logIds()).includes(106) && (await blocked()).includes("n:bee"), { blocked: await blocked() });

    // 8
    await openLog();
    await page.locator("#cl-list .cl-unblock").click();
    await inject([row(107, null, "Bee", "unblocked")]);
    check("8 Unblock all clears + B shown", (await blocked()).length === 0 && (await logIds()).includes(107), { blocked: await blocked(), ids: await logIds() });

    // 9
    const evil = "<img src=x onerror=window.__xss=1>";
    await inject([row(108, UID_C, "Cat", evil)]);
    await openLog();
    await page.waitForTimeout(300);
    const x = await page.evaluate(() => window.__xss);
    const txts = await page.locator("#cl-list .cl-txt").allTextContents();
    const imgs = await page.locator("#cl-list img, #chat-stack img").count();
    check("9 escaped, no XSS", x === undefined && txts.includes(evil) && imgs === 0, { x, imgs, literal: txts.includes(evil) });

    check("no uncaught page errors", errors.length === 0, errors);
  } finally {
    await browser.close();
    server.kill("SIGTERM");
  }
  console.log(fails ? `\n${fails} FAILED` : "\nALL PASS");
  process.exit(fails ? 1 : 0);
}
main().catch((e) => { console.error(e); process.exit(1); });
