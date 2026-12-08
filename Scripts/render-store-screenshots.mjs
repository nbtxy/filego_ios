#!/usr/bin/env node
/**
 * Redesigned App Store screenshot composer for Stolnk iOS (v1.2.0).
 *
 * Renders high-contrast editorial App Store posters via headless Google Chrome:
 *   - APP_IPHONE_67  (1320 x 2868) -> fastlane/screenshots/{zh-Hans,zh-Hant,en-US}/01..06.png
 *   - APP_IPHONE_DUO (2853 x 2007) -> fastlane/screenshots-duo/{zh-Hans,zh-Hant,en-US}/01..06.png
 *
 * Usage:
 *   node Scripts/render-store-screenshots.mjs [--only 01] [--locale zh-Hans] [--device iphone|duo|all]
 */

import { execFileSync } from "node:child_process";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";

const CHROME = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome";
const ROOT = resolve(new URL("..", import.meta.url).pathname);
const SHOTS = join(ROOT, "build", "shots");
const OUT_IPHONE = join(ROOT, "fastlane", "screenshots");
const OUT_DUO = join(ROOT, "fastlane", "screenshots-duo");

const argv = process.argv.slice(2);
function opt(flag, fallback = null) {
  const idx = argv.indexOf(flag);
  return idx >= 0 && argv[idx + 1] ? argv[idx + 1] : fallback;
}
const ONLY_SLIDE = opt("--only");
const ONLY_LOCALE = opt("--locale");
const DEVICE_MODE = opt("--device", "all");

const SLIDES = [
  {
    id: "01",
    theme: "dark",
    raw: {
      iphone: { zh: "01-drive.png", en: "en-drive.png" },
      duo: { zh: "duo-land-zh-drive.png", en: "duo-land-en-drive.png" },
    },
    copy: {
      "zh-Hans": {
        eyebrow: "STOLNK 1.2 · 端到端加密收件箱",
        headline: ["一条专属链接", "收发全平台文件"],
        accentLine: 1,
        sub: "电脑浏览器打开你的地址直接传，手机秒收。不用装 App、不用加好友。",
        pills: ["yourname.stolnk.com", "端到端加密 E2EE", "免注册即用"],
        floatingBadge: { icon: "lock", title: "端到端加密", sub: "仅你的设备可解密" },
      },
      "zh-Hant": {
        eyebrow: "STOLNK 1.2 · 端對端加密收件匣",
        headline: ["一條專屬連結", "收發全平台檔案"],
        accentLine: 1,
        sub: "電腦瀏覽器開啟你的位址直接傳，手機秒收。免裝 App、免加好友。",
        pills: ["yourname.stolnk.com", "端對端加密 E2EE", "免註冊即用"],
        floatingBadge: { icon: "lock", title: "端對端加密", sub: "僅你的裝置可解密" },
      },
      "en-US": {
        eyebrow: "STOLNK 1.2 · PRIVATE FILE INBOX",
        headline: ["One Private Link.", "Files to Your iPhone."],
        accentLine: 1,
        sub: "Drop files in any browser — encrypted end-to-end and delivered straight to your phone.",
        pills: ["yourname.stolnk.com", "End-to-End Encrypted", "No App Needed"],
        floatingBadge: { icon: "lock", title: "E2E Encrypted", sub: "Only your device unlocks" },
      },
    },
  },
  {
    id: "02",
    theme: "paper",
    raw: {
      iphone: { zh: "02-html.png", en: "en-html.png" },
      duo: { zh: "duo-land-zh-html.png", en: "duo-land-en-html.png" },
    },
    copy: {
      "zh-Hans": {
        eyebrow: "AI 产出原生预览",
        headline: ["AI 生成的 HTML", "手机打开就能看"],
        accentLine: 1,
        sub: "图表、分析报告、交互页面直接渲染，不用压缩包，不再对着源码发呆。",
        pills: ["原生渲染网页", "离线秒开", "一键分享链接"],
        floatingBadge: { icon: "spark", title: "HTML 原生渲染", sub: "图表与交互完整呈现" },
      },
      "zh-Hant": {
        eyebrow: "AI 產出原生預覽",
        headline: ["AI 生成的 HTML", "手機打開就能看"],
        accentLine: 1,
        sub: "圖表、分析報告、互動頁面直接渲染，免壓縮檔，不再對著原始碼發呆。",
        pills: ["原生渲染網頁", "離線秒開", "一鍵分享連結"],
        floatingBadge: { icon: "spark", title: "HTML 原生渲染", sub: "圖表與互動完整呈現" },
      },
      "en-US": {
        eyebrow: "BUILT FOR AI WORKFLOWS",
        headline: ["AI HTML Reports,", "Rendered Live"],
        accentLine: 1,
        sub: "Interactive dashboards and web pages open natively on iPhone — never raw source code.",
        pills: ["Live HTML Viewer", "Offline Ready", "Instant Preview"],
        floatingBadge: { icon: "spark", title: "Native HTML", sub: "Charts & pages, live" },
      },
    },
  },
  {
    id: "03",
    theme: "dark",
    raw: {
      iphone: { zh: "03-markdown.png", en: "en-markdown.png" },
      duo: { zh: "duo-land-zh-markdown.png", en: "duo-land-en-markdown.png" },
    },
    copy: {
      "zh-Hans": {
        eyebrow: "优雅文档阅读器",
        headline: ["Markdown 笔记", "读起来像成品"],
        accentLine: 1,
        sub: "标题、表格、任务清单与代码高亮自动排版，把 AI 回答和会议纪要装进口袋。",
        pills: ["表格与清单", "代码语法高亮", "护眼纸感排版"],
        floatingBadge: { icon: "doc", title: "自动精致排版", sub: "表格 · 清单 · 代码块" },
      },
      "zh-Hant": {
        eyebrow: "優雅文件閱讀器",
        headline: ["Markdown 筆記", "讀起來像成品"],
        accentLine: 1,
        sub: "標題、表格、任務清單與程式碼高亮自動排版，把 AI 產出與會議紀要裝進口袋。",
        pills: ["表格與清單", "程式碼語法高亮", "護眼紙感排版"],
        floatingBadge: { icon: "doc", title: "自動精緻排版", sub: "表格 · 清單 · 程式碼" },
      },
      "en-US": {
        eyebrow: "EDITORIAL READER",
        headline: ["Markdown Typeset", "Like a Publication"],
        accentLine: 1,
        sub: "Headings, tables, checklists, and syntax-highlighted code — ready to read anywhere.",
        pills: ["Tables & Tasks", "Syntax Highlighting", "Paper-Like Focus"],
        floatingBadge: { icon: "doc", title: "Clean Typesetting", sub: "Tables · Code · Tasks" },
      },
    },
  },
  {
    id: "04",
    theme: "paper",
    patchEnInbox: true,
    raw: {
      iphone: { zh: "inbox3.png", en: "en-inbox.png" },
      duo: { zh: "duo-land-zh-inbox2.png", en: "duo-land-en-inbox2.png" },
    },
    copy: {
      "zh-Hans": {
        eyebrow: "全平台高速互传",
        headline: ["永久专属子域名", "跨设备高速直传"],
        accentLine: 0,
        sub: "同 Wi-Fi 自动局域网加密直连，离线云端暂存并推送提醒，点击通知直达收件箱。",
        pills: ["iOS · Mac · Win · Android", "局域网直传", "离线推送提醒"],
        floatingBadge: { icon: "bolt", title: "局域网直传", sub: "同 Wi-Fi 满速零流量" },
      },
      "zh-Hant": {
        eyebrow: "全平台高速互傳",
        headline: ["永久專屬子網域", "跨裝置高速直傳"],
        accentLine: 0,
        sub: "同 Wi-Fi 自動區網加密直連，離線雲端暫存並推播提醒，點擊通知直達收件匣。",
        pills: ["iOS · Mac · Win · Android", "區網直傳", "離線推播提醒"],
        floatingBadge: { icon: "bolt", title: "區網直傳", sub: "同 Wi-Fi 滿速零流量" },
      },
      "en-US": {
        eyebrow: "ALL-PLATFORM FAST TRANSFER",
        headline: ["Permanent Address.", "Fast LAN Direct."],
        accentLine: 1,
        sub: "Free permanent subdomain for every iPhone. Auto LAN P2P speed & encrypted cloud relay.",
        pills: ["iOS · Mac · Win · Android", "Auto LAN Direct", "Push Alerts"],
        floatingBadge: { icon: "bolt", title: "LAN Direct", sub: "Full Wi-Fi speed, E2EE" },
      },
    },
  },
  {
    id: "05",
    theme: "dark",
    raw: {
      iphone: { zh: "05-qr.png", en: "en-qr.png" },
      duo: { zh: "duo-land-zh-qr.png", en: "duo-land-en-qr.png" },
    },
    copy: {
      "zh-Hans": {
        eyebrow: "当面秒传 · 实时剪贴板",
        headline: ["扫个码就能传", "对方不用装 App"],
        accentLine: 0,
        sub: "当面传原图与大文件，扫码打开网页即传；更支持跨设备实时双向共享剪贴板。",
        pills: ["扫码零门槛", "原图无损直传", "跨设备共享剪贴板"],
        floatingBadge: { icon: "qr", title: "扫码即传", sub: "免加好友 · 原图无损" },
      },
      "zh-Hant": {
        eyebrow: "當面秒傳 · 即時剪貼簿",
        headline: ["掃個碼就能傳", "對方免裝 App"],
        accentLine: 0,
        sub: "當面傳原圖與大檔案，掃碼開啟網頁即傳；更支援跨裝置即時雙向共享剪貼簿。",
        pills: ["掃碼零門檻", "原圖無損直傳", "跨裝置共享剪貼簿"],
        floatingBadge: { icon: "qr", title: "掃碼即傳", sub: "免加好友 · 原圖無損" },
      },
      "en-US": {
        eyebrow: "IN-PERSON QR · LIVE CLIPBOARD",
        headline: ["Scan to Send.", "Zero Friction."],
        accentLine: 0,
        sub: "Show your QR code in person to receive full-res files, plus sync your clipboard live across devices.",
        pills: ["Scan & Drop", "Full-Res Originals", "Live Clipboard Sync"],
        floatingBadge: { icon: "qr", title: "Scan & Drop", sub: "No app for the sender" },
      },
    },
  },
  {
    id: "06",
    theme: "paper",
    patchPlan: true,
    raw: {
      iphone: { zh: "06-plan.png", en: "en-plan.png" },
      duo: { zh: "duo-land-zh-plan.png", en: "duo-land-en-plan.png" },
    },
    copy: {
      "zh-Hans": {
        eyebrow: "隐私优先 · 灵活可选",
        headline: ["免费就能好用", "进阶按需解锁"],
        accentLine: 0,
        sub: "自带 ZIP 压缩解压与密码隐藏空间；可选会员解锁 20 GB 单文件与公开下载链接。",
        pills: ["无广告零追踪", "20 GB 大文件", "全设备共享会员"],
        floatingBadge: { icon: "shield", title: "隐私无追踪", sub: "支持密码隐藏保险箱" },
      },
      "zh-Hant": {
        eyebrow: "隱私優先 · 彈性可選",
        headline: ["免費就能好用", "進階按需解鎖"],
        accentLine: 0,
        sub: "內建 ZIP 壓縮解壓與密碼隱藏空間；可選會員解鎖 20 GB 單檔與公開下載連結。",
        pills: ["無廣告零追蹤", "20 GB 大檔案", "全裝置共享會員"],
        floatingBadge: { icon: "shield", title: "隱私無追蹤", sub: "支援密碼隱藏保險箱" },
      },
      "en-US": {
        eyebrow: "PRIVACY FIRST · OPTIONAL PRO",
        headline: ["Free to Start.", "Built for Privacy."],
        accentLine: 0,
        sub: "Built-in ZIP archive & password-hidden vault. Optional Pro unlocks 20 GB files & share links.",
        pills: ["Zero Ads & Tracking", "Up to 20 GB Files", "Synced Across Devices"],
        floatingBadge: { icon: "shield", title: "Zero Tracking", sub: "Private password vault" },
      },
    },
  },
];

function iconSvg(kind, color) {
  const s = `width="26" height="26" viewBox="0 0 24 24" fill="none" stroke="${color}" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round"`;
  switch (kind) {
    case "lock":
      return `<svg ${s}><rect x="4" y="11" width="16" height="10" rx="2.5"/><path d="M8 11V7a4 4 0 0 1 8 0v4"/></svg>`;
    case "spark":
      return `<svg ${s}><path d="M12 2l2.4 7.2L22 12l-7.6 2.8L12 22l-2.4-7.2L2 12l7.6-2.8z"/></svg>`;
    case "doc":
      return `<svg ${s}><path d="M14 2H6a2 2 0 0 0-2 2v16a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2V8z"/><polyline points="14 2 14 8 20 8"/><line x1="8" y1="13" x2="16" y2="13"/><line x1="8" y1="17" x2="13" y2="17"/></svg>`;
    case "bolt":
      return `<svg ${s}><polygon points="13 2 3 14 12 14 11 22 21 10 12 10 13 2"/></svg>`;
    case "qr":
      return `<svg ${s}><rect x="3" y="3" width="7" height="7" rx="1"/><rect x="14" y="3" width="7" height="7" rx="1"/><rect x="3" y="14" width="7" height="7" rx="1"/><path d="M14 14h3v3h-3zM18 18h3v3h-3zM18 14h3"/></svg>`;
    default:
      return `<svg ${s}><path d="M12 22s8-4 8-10V5l-8-3-8 3v7c0 6 8 10 8 10z"/><polyline points="9 12 11 14 15 10"/></svg>`;
  }
}

function dataUrl(filePath) {
  const buf = readFileSync(filePath);
  return `data:image/png;base64,${buf.toString("base64")}`;
}

function esc(s) {
  return s.replaceAll("&", "&amp;").replaceAll("<", "&lt;").replaceAll(">", "&gt;");
}

function buildIphoneHtml(slide, locale, screenDataUrl) {
  const c = slide.copy[locale];
  const dark = slide.theme === "dark";
  const isEn = locale === "en-US";
  const fontFamily = isEn
    ? `"-apple-system", "SF Pro Display", "Helvetica Neue", sans-serif`
    : locale === "zh-Hant"
      ? `"PingFang TC", "-apple-system", "SF Pro Display", sans-serif`
      : `"PingFang SC", "-apple-system", "SF Pro Display", sans-serif`;

  const bgCss = dark
    ? `background: radial-gradient(ellipse 90% 55% at 50% 64%, rgba(199, 227, 107, 0.22), transparent 68%),
       radial-gradient(circle at 18% 8%, rgba(45, 110, 82, 0.35), transparent 45%),
       linear-gradient(180deg, #0A1914 0%, #0F241D 52%, #07120E 100%);`
    : `background: radial-gradient(ellipse 85% 48% at 50% 62%, rgba(199, 227, 107, 0.28), transparent 65%),
       linear-gradient(180deg, #FAF7EE 0%, #F2ECDC 55%, #E9E2CE 100%);`;

  const gridOverlay = dark
    ? `background-image: radial-gradient(rgba(199, 227, 107, 0.14) 1.5px, transparent 1.5px); background-size: 40px 40px; opacity: 0.45;`
    : `background-image: radial-gradient(rgba(16, 32, 27, 0.10) 1.5px, transparent 1.5px); background-size: 40px 40px; opacity: 0.45;`;

  const headlineHtml = c.headline
    .map((line, i) => {
      if (i === c.accentLine) {
        return dark
          ? `<span class="hl-accent-dark">${esc(line)}</span>`
          : `<span class="hl-accent-light">${esc(line)}</span>`;
      }
      return `<span>${esc(line)}</span>`;
    })
    .join("<br/>");

  const pillsHtml = c.pills
    .map((p) => `<span class="pill">${esc(p)}</span>`)
    .join("");

  // Fix en-inbox.png "Checking..." & "2 GB" text seamlessly with pixel-matched overlay inside the screen.
  const enInboxPatch =
    slide.patchEnInbox && locale === "en-US"
      ? `
      <div style="position:absolute;left:4.2%;right:4.2%;top:42.4%;height:17.2%;background:#FFFFFF;border-radius:26px;padding:0 4.5%;display:flex;flex-direction:column;justify-content:space-between;font-family:-apple-system,'SF Pro Text',sans-serif;box-sizing:border-box;">
        <div style="display:flex;align-items:center;justify-content:space-between;height:31%;border-bottom:1px solid #ECEAE3;font-size:32px;color:#111D18;font-weight:450;">
          <span>Subdomain</span>
          <span style="color:#6F7671;display:flex;align-items:center;gap:10px;">Permanent <span style="opacity:.45;font-size:34px;">›</span></span>
        </div>
        <div style="display:flex;align-items:center;height:36%;border-bottom:1px solid #ECEAE3;font-size:24px;line-height:1.35;color:#6E756F;">
          maya.stolnk.com is yours permanently, and you can change it at any time.
        </div>
        <div style="display:flex;align-items:center;justify-content:space-between;height:33%;font-size:32px;color:#111D18;">
          <span>Shown to senders</span>
          <span style="color:#6F7671;display:flex;align-items:center;gap:10px;">maya <span style="opacity:.45;font-size:34px;">›</span></span>
        </div>
      </div>
      <div style="position:absolute;right:8.5%;top:64.0%;background:#FFFFFF;padding:4px 10px;font-family:-apple-system,'SF Pro Text',sans-serif;font-size:31px;color:#6F7671;">20 GB</div>
      `
      : "";

  const planPatchIphone = slide.patchPlan
    ? locale === "en-US"
      ? `
      <div style="position:absolute;left:9.0%;top:74.0%;width:45%;height:3.0%;background:#FCFBF8;display:flex;align-items:center;font-family:-apple-system,'SF Pro Text',sans-serif;font-size:32px;color:#111D18;font-weight:450;">US$4.99 / year</div>
      <div style="position:absolute;left:28%;right:28%;top:83.2%;height:3.2%;background:#17271E;display:flex;align-items:center;justify-content:center;font-family:-apple-system,'SF Pro Text',sans-serif;font-size:30px;color:#FFFFFF;font-weight:600;">US$4.99 / year</div>
      <div style="position:absolute;left:9.0%;top:93.5%;width:45%;height:3.0%;background:#FCFBF8;display:flex;align-items:center;font-family:-apple-system,'SF Pro Text',sans-serif;font-size:32px;color:#111D18;font-weight:450;">US$14.99 once</div>
      `
      : `
      <div style="position:absolute;left:8.8%;top:68.6%;width:45%;height:3.1%;background:#FCFBF8;display:flex;align-items:center;font-family:'PingFang SC',-apple-system,sans-serif;font-size:33px;color:#111D18;font-weight:450;">US$4.99 / 年</div>
      <div style="position:absolute;left:28%;right:28%;top:76.1%;height:3.2%;background:#17271E;display:flex;align-items:center;justify-content:center;font-family:'PingFang SC',-apple-system,sans-serif;font-size:30px;color:#FFFFFF;font-weight:600;">US$4.99 / 年</div>
      <div style="position:absolute;left:8.8%;top:88.0%;width:52%;height:3.1%;background:#FCFBF8;display:flex;align-items:center;font-family:'PingFang SC',-apple-system,sans-serif;font-size:33px;color:#111D18;font-weight:450;">${locale === "zh-Hant" ? "US$14.99 一次買斷" : "US$14.99 一次买断"}</div>
      <div style="position:absolute;left:22%;right:22%;top:95.2%;height:3.2%;background:#17271E;display:flex;align-items:center;justify-content:center;font-family:'PingFang SC',-apple-system,sans-serif;font-size:30px;color:#FFFFFF;font-weight:600;">${locale === "zh-Hant" ? "終身買斷 · US$14.99" : "终身买断 · US$14.99"}</div>
      `
    : "";

  const badgeIconColor = dark ? "#0D1F19" : "#C7E36B";
  const badgeIconBg = dark ? "#C7E36B" : "#10221C";

  return `<!DOCTYPE html>
<html>
<head>
<meta charset="utf-8" />
<style>
  * { box-sizing: border-box; margin: 0; padding: 0; }
  html, body {
    width: 1320px; height: 2868px; overflow: hidden;
    font-family: ${fontFamily};
    -webkit-font-smoothing: antialiased;
  }
  .canvas {
    position: relative;
    width: 1320px; height: 2868px;
    ${bgCss}
    display: flex; flex-direction: column; align-items: center;
    padding: 94px 82px 0;
  }
  .dots {
    position: absolute; inset: 0; pointer-events: none;
    ${gridOverlay}
    mask-image: linear-gradient(180deg, rgba(0,0,0,0.9) 0%, rgba(0,0,0,0.2) 55%, transparent 100%);
  }
  .header {
    position: relative; z-index: 2;
    width: 100%;
    display: flex; flex-direction: column; align-items: center; text-align: center;
  }
  .eyebrow {
    display: inline-flex; align-items: center; gap: 14px;
    padding: 14px 28px;
    border-radius: 999px;
    font-size: 27px; font-weight: 700; letter-spacing: 0.08em;
    color: ${dark ? "#D7EE8B" : "#17332A"};
    background: ${dark ? "rgba(199, 227, 107, 0.12)" : "rgba(16, 34, 28, 0.07)"};
    border: 1.5px solid ${dark ? "rgba(199, 227, 107, 0.34)" : "rgba(16, 34, 28, 0.14)"};
    margin-bottom: 40px;
  }
  .eyebrow-dot {
    width: 14px; height: 14px; border-radius: 50%;
    background: #C7E36B;
    box-shadow: 0 0 16px rgba(199, 227, 107, 0.9);
  }
  h1 {
    font-size: ${isEn ? "104px" : "112px"};
    font-weight: 800;
    line-height: ${isEn ? "1.08" : "1.14"};
    letter-spacing: ${isEn ? "-0.03em" : "-0.02em"};
    color: ${dark ? "#FFFFFF" : "#0F211B"};
    margin-bottom: 34px;
  }
  .hl-accent-dark {
    color: #C7E36B;
  }
  .hl-accent-light {
    position: relative;
    display: inline-block;
    color: #0F211B;
    z-index: 1;
  }
  .hl-accent-light::after {
    content: "";
    position: absolute; left: -10px; right: -10px; bottom: 8px; height: 28px;
    background: rgba(199, 227, 107, 0.72);
    border-radius: 10px;
    z-index: -1;
  }
  .sub {
    font-size: ${isEn ? "38px" : "40px"};
    line-height: 1.48;
    font-weight: 500;
    max-width: 1060px;
    color: ${dark ? "rgba(232, 240, 236, 0.80)" : "rgba(25, 45, 38, 0.74)"};
    margin-bottom: 42px;
  }
  .pills {
    display: flex; flex-wrap: wrap; justify-content: center; gap: 16px;
    margin-bottom: 46px;
  }
  .pill {
    display: inline-flex; align-items: center; gap: 10px;
    padding: 14px 28px;
    border-radius: 999px;
    font-size: 27px; font-weight: 600;
    color: ${dark ? "#EAF3EE" : "#152B23"};
    background: ${dark ? "rgba(255, 255, 255, 0.08)" : "rgba(255, 255, 255, 0.88)"};
    border: 1.5px solid ${dark ? "rgba(255, 255, 255, 0.14)" : "rgba(16, 34, 28, 0.10)"};
    box-shadow: ${dark ? "none" : "0 4px 16px rgba(16, 34, 28, 0.05)"};
  }
  .pill-primary {
    background: ${dark ? "rgba(199, 227, 107, 0.16)" : "#10221C"};
    color: ${dark ? "#DDF296" : "#F6F3EB"};
    border-color: ${dark ? "rgba(199, 227, 107, 0.42)" : "#10221C"};
  }
  .phone-stage {
    position: relative; z-index: 2;
    width: 1030px;
    margin-top: 6px;
    flex: 1;
    display: flex; justify-content: center;
  }
  .phone-frame {
    position: relative;
    width: 1008px;
    height: 2140px;
    padding: 24px;
    border-radius: 112px;
    background: linear-gradient(145deg, #2F3A35 0%, #111715 38%, #090D0B 100%);
    box-shadow:
      0 60px 140px rgba(0, 0, 0, ${dark ? "0.68" : "0.28"}),
      0 18px 44px rgba(0, 0, 0, ${dark ? "0.45" : "0.18"}),
      inset 0 0 0 3px rgba(255, 255, 255, 0.18),
      inset 0 0 0 6px rgba(0, 0, 0, 0.65);
  }
  .phone-screen {
    position: relative;
    width: 100%; height: 100%;
    border-radius: 90px;
    overflow: hidden;
    background: #F6F3EB;
  }
  .phone-screen img {
    width: 100%;
    height: auto;
    display: block;
  }
  .bottom-chip {
    position: absolute;
    left: 50%;
    bottom: 44px;
    transform: translateX(-50%);
    z-index: 5;
    display: flex; align-items: center; gap: 18px;
    padding: 18px 30px 18px 20px;
    border-radius: 999px;
    background: ${dark ? "rgba(12, 27, 22, 0.94)" : "rgba(16, 34, 28, 0.94)"};
    border: 2px solid rgba(199, 227, 107, 0.48);
    box-shadow: 0 20px 52px rgba(0, 0, 0, 0.42);
    white-space: nowrap;
  }
  .fb-icon {
    width: 50px; height: 50px; border-radius: 50%;
    background: #C7E36B;
    display: flex; align-items: center; justify-content: center;
    flex-shrink: 0;
  }
  .fb-title {
    font-size: 27px; font-weight: 700;
    color: #FFFFFF;
    line-height: 1.15;
  }
  .fb-sub {
    font-size: 22px; font-weight: 500;
    color: rgba(225, 236, 230, 0.78);
    margin-top: 2px;
  }
</style>
</head>
<body>
  <div class="canvas">
    <div class="dots"></div>
    <div class="header">
      <div class="eyebrow"><span class="eyebrow-dot"></span>${esc(c.eyebrow)}</div>
      <h1>${headlineHtml}</h1>
      <p class="sub">${esc(c.sub)}</p>
      <div class="pills">${c.pills.map((p, i) => `<span class="pill${i === 0 ? " pill-primary" : ""}">${esc(p)}</span>`).join("")}</div>
    </div>
    <div class="phone-stage">
      <div class="phone-frame">
        <div class="phone-screen">
          <img src="${screenDataUrl}" alt="" />
          ${enInboxPatch}
          ${planPatchIphone}
        </div>
      </div>
    </div>
  </div>
</body>
</html>`;
}

function buildDuoHtml(slide, locale, screenDataUrl) {
  const c = slide.copy[locale];
  const dark = slide.theme === "dark";
  const isEn = locale === "en-US";
  const fontFamily = isEn
    ? `"-apple-system", "SF Pro Display", "Helvetica Neue", sans-serif`
    : locale === "zh-Hant"
      ? `"PingFang TC", "-apple-system", "SF Pro Display", sans-serif`
      : `"PingFang SC", "-apple-system", "SF Pro Display", sans-serif`;

  const bgCss = dark
    ? `background: radial-gradient(ellipse 65% 80% at 72% 52%, rgba(199, 227, 107, 0.22), transparent 68%),
       radial-gradient(circle at 12% 14%, rgba(45, 110, 82, 0.34), transparent 45%),
       linear-gradient(135deg, #0A1914 0%, #10261E 54%, #07120E 100%);`
    : `background: radial-gradient(ellipse 62% 75% at 72% 52%, rgba(199, 227, 107, 0.28), transparent 68%),
       linear-gradient(135deg, #FAF7EE 0%, #F1EBDA 55%, #E8E0CB 100%);`;

  const gridOverlay = dark
    ? `background-image: radial-gradient(rgba(199, 227, 107, 0.14) 1.5px, transparent 1.5px); background-size: 44px 44px; opacity: 0.4;`
    : `background-image: radial-gradient(rgba(16, 32, 27, 0.10) 1.5px, transparent 1.5px); background-size: 44px 44px; opacity: 0.4;`;

  const headlineHtml = c.headline
    .map((line, i) => {
      if (i === c.accentLine) {
        return dark
          ? `<span class="hl-accent-dark">${esc(line)}</span>`
          : `<span class="hl-accent-light">${esc(line)}</span>`;
      }
      return `<span>${esc(line)}</span>`;
    })
    .join("<br/>");

  const pillsHtml = c.pills
    .map((p) => `<div class="pill"><span class="pill-dot"></span>${esc(p)}</div>`)
    .join("");

  const badgeIconColor = dark ? "#0D1F19" : "#C7E36B";
  const badgeIconBg = dark ? "#C7E36B" : "#10221C";

  return `<!DOCTYPE html>
<html>
<head>
<meta charset="utf-8" />
<style>
  * { box-sizing: border-box; margin: 0; padding: 0; }
  html, body {
    width: 2853px; height: 2007px; overflow: hidden;
    font-family: ${fontFamily};
    -webkit-font-smoothing: antialiased;
  }
  .canvas {
    position: relative;
    width: 2853px; height: 2007px;
    ${bgCss}
    display: flex; align-items: center; justify-content: space-between;
    padding: 120px 130px;
    gap: 96px;
  }
  .dots {
    position: absolute; inset: 0; pointer-events: none;
    ${gridOverlay}
  }
  .left {
    position: relative; z-index: 2;
    width: 1010px;
    display: flex; flex-direction: column; align-items: flex-start;
  }
  .eyebrow {
    display: inline-flex; align-items: center; gap: 14px;
    padding: 15px 30px;
    border-radius: 999px;
    font-size: 28px; font-weight: 700; letter-spacing: 0.08em;
    color: ${dark ? "#D7EE8B" : "#17332A"};
    background: ${dark ? "rgba(199, 227, 107, 0.12)" : "rgba(16, 34, 28, 0.07)"};
    border: 1.5px solid ${dark ? "rgba(199, 227, 107, 0.34)" : "rgba(16, 34, 28, 0.14)"};
    margin-bottom: 52px;
  }
  .eyebrow-dot {
    width: 14px; height: 14px; border-radius: 50%;
    background: #C7E36B;
    box-shadow: 0 0 16px rgba(199, 227, 107, 0.9);
  }
  h1 {
    font-size: ${isEn ? "112px" : "118px"};
    font-weight: 800;
    line-height: ${isEn ? "1.08" : "1.14"};
    letter-spacing: ${isEn ? "-0.03em" : "-0.02em"};
    color: ${dark ? "#FFFFFF" : "#0F211B"};
    margin-bottom: 42px;
  }
  .hl-accent-dark { color: #C7E36B; }
  .hl-accent-light {
    position: relative; display: inline-block; color: #0F211B; z-index: 1;
  }
  .hl-accent-light::after {
    content: "";
    position: absolute; left: -10px; right: -10px; bottom: 8px; height: 30px;
    background: rgba(199, 227, 107, 0.72);
    border-radius: 10px;
    z-index: -1;
  }
  .sub {
    font-size: ${isEn ? "40px" : "42px"};
    line-height: 1.52;
    font-weight: 500;
    color: ${dark ? "rgba(232, 240, 236, 0.80)" : "rgba(25, 45, 38, 0.74)"};
    margin-bottom: 56px;
  }
  .pills {
    display: flex; flex-direction: column; gap: 20px;
    margin-bottom: 52px;
  }
  .pill {
    display: inline-flex; align-items: center; gap: 18px;
    padding: 18px 32px;
    border-radius: 22px;
    font-size: 32px; font-weight: 600;
    color: ${dark ? "#EAF3EE" : "#152B23"};
    background: ${dark ? "rgba(255, 255, 255, 0.08)" : "rgba(255, 255, 255, 0.85)"};
    border: 1.5px solid ${dark ? "rgba(255, 255, 255, 0.14)" : "rgba(16, 34, 28, 0.10)"};
    box-shadow: ${dark ? "none" : "0 6px 20px rgba(16, 34, 28, 0.06)"};
  }
  .pill-dot {
    width: 14px; height: 14px; border-radius: 50%;
    background: ${dark ? "#C7E36B" : "#3E6B24"};
    flex-shrink: 0;
  }
  .floating-badge {
    display: inline-flex; align-items: center; gap: 20px;
    padding: 22px 32px 22px 22px;
    border-radius: 28px;
    background: ${dark ? "rgba(18, 38, 31, 0.92)" : "rgba(255, 255, 255, 0.94)"};
    border: 2px solid ${dark ? "rgba(199, 227, 107, 0.45)" : "rgba(16, 34, 28, 0.10)"};
    box-shadow: 0 20px 54px rgba(0, 0, 0, ${dark ? "0.42" : "0.14"});
  }
  .fb-icon {
    width: 60px; height: 60px; border-radius: 18px;
    background: ${badgeIconBg};
    display: flex; align-items: center; justify-content: center;
    flex-shrink: 0;
  }
  .fb-title {
    font-size: 30px; font-weight: 700;
    color: ${dark ? "#FFFFFF" : "#0F211B"};
    line-height: 1.2;
  }
  .fb-sub {
    font-size: 24px; font-weight: 500;
    color: ${dark ? "rgba(225, 236, 230, 0.72)" : "rgba(25, 45, 38, 0.64)"};
    margin-top: 4px;
  }
  .right {
    position: relative; z-index: 2;
    flex: 1;
    display: flex; align-items: center; justify-content: center;
  }
  .duo-frame {
    width: 1520px;
    padding: 28px;
    border-radius: 68px;
    background: linear-gradient(145deg, #2D3632 0%, #111715 40%, #080C0A 100%);
    box-shadow:
      0 54px 130px rgba(0, 0, 0, ${dark ? "0.65" : "0.26"}),
      0 18px 44px rgba(0, 0, 0, ${dark ? "0.42" : "0.16"}),
      inset 0 0 0 3px rgba(255, 255, 255, 0.16),
      inset 0 0 0 6px rgba(0, 0, 0, 0.65);
  }
  .duo-screen {
    position: relative;
    width: 100%;
    border-radius: 44px;
    overflow: hidden;
    background: #F6F3EB;
  }
  .duo-screen img {
    width: 100%; height: auto; display: block;
  }
</style>
</head>
<body>
  <div class="canvas">
    <div class="dots"></div>
    <div class="left">
      <div class="eyebrow"><span class="eyebrow-dot"></span>${esc(c.eyebrow)}</div>
      <h1>${headlineHtml}</h1>
      <p class="sub">${esc(c.sub)}</p>
      <div class="pills">${pillsHtml}</div>
      <div class="floating-badge">
        <div class="fb-icon">${iconSvg(c.floatingBadge.icon, badgeIconColor)}</div>
        <div>
          <div class="fb-title">${esc(c.floatingBadge.title)}</div>
          <div class="fb-sub">${esc(c.floatingBadge.sub)}</div>
        </div>
      </div>
    </div>
    <div class="right">
      <div class="duo-frame">
        <div class="duo-screen">
          <img src="${screenDataUrl}" alt="" />
          ${
            slide.patchPlan
              ? `<div style="position:absolute;left:3.8%;top:91.4%;width:32%;height:4.4%;background:#FCFBF8;display:flex;align-items:center;font-family:${fontFamily};font-size:34px;color:#111D18;font-weight:450;">${locale === "en-US" ? "US$4.99 / year" : "US$4.99 / 年"}</div>`
              : ""
          }
        </div>
      </div>
    </div>
  </div>
</body>
</html>`;
}

function buildStripAlphaBin(workDir) {
  const src = join(workDir, "strip_alpha.swift");
  const bin = join(workDir, "strip_alpha");
  writeFileSync(
    src,
    `
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
let src = URL(fileURLWithPath: CommandLine.arguments[1])
let dst = URL(fileURLWithPath: CommandLine.arguments[2])
guard let imgSource = CGImageSourceCreateWithURL(src as CFURL, nil),
      let cg = CGImageSourceCreateImageAtIndex(imgSource, 0, nil) else { exit(1) }
let w = cg.width, h = cg.height
let cs = CGColorSpaceCreateDeviceRGB()
guard let ctx = CGContext(
  data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
  space: cs, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
) else { exit(2) }
ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
guard let rgb = ctx.makeImage(),
      let dest = CGImageDestinationCreateWithURL(dst as CFURL, UTType.png.identifier as CFString, 1, nil)
else { exit(3) }
CGImageDestinationAddImage(dest, rgb, nil)
guard CGImageDestinationFinalize(dest) else { exit(4) }
`,
    "utf8"
  );
  execFileSync("swiftc", ["-O", src, "-o", bin], {
    stdio: "pipe",
    env: { ...process.env, CLANG_MODULE_CACHE_PATH: "/tmp/clang-module-cache" },
  });
  return bin;
}

function renderOne(html, width, height, outPath, workDir, stripBin) {
  const htmlPath = join(workDir, "page.html");
  const rawPng = join(workDir, "raw.png");
  const profileDir = join(workDir, "chrome-profile");
  mkdirSync(profileDir, { recursive: true });
  writeFileSync(htmlPath, html, "utf8");
  execFileSync(
    CHROME,
    [
      "--headless=new",
      "--disable-gpu",
      "--no-sandbox",
      "--hide-scrollbars",
      "--force-device-scale-factor=1",
      `--user-data-dir=${profileDir}`,
      `--window-size=${width},${height}`,
      "--virtual-time-budget=2000",
      `--screenshot=${rawPng}`,
      `file://${htmlPath}`,
    ],
    { stdio: "pipe" }
  );
  execFileSync(stripBin, [rawPng, outPath], { stdio: "pipe" });
}

const workDir = mkdtempSync(join("/tmp", "stolnk-shots-"));
try {
  const stripBin = buildStripAlphaBin(workDir);
  const locales = ONLY_LOCALE ? [ONLY_LOCALE] : ["zh-Hans", "zh-Hant", "en-US"];
  const slides = ONLY_SLIDE ? SLIDES.filter((s) => s.id === ONLY_SLIDE) : SLIDES;
  const devices = DEVICE_MODE === "all" ? ["iphone", "duo"] : [DEVICE_MODE];

  for (const device of devices) {
    const outRoot = device === "iphone" ? OUT_IPHONE : OUT_DUO;
    const [W, H] = device === "iphone" ? [1320, 2868] : [2853, 2007];
    for (const locale of locales) {
      const dir = join(outRoot, locale);
      mkdirSync(dir, { recursive: true });
      const langKey = locale === "en-US" ? "en" : "zh";
      for (const slide of slides) {
        const rawPath = join(SHOTS, slide.raw[device][langKey]);
        const imgUrl = dataUrl(rawPath);
        const html =
          device === "iphone"
            ? buildIphoneHtml(slide, locale, imgUrl)
            : buildDuoHtml(slide, locale, imgUrl);
        const outPath = join(dir, `${slide.id}.png`);
        renderOne(html, W, H, outPath, workDir, stripBin);
        console.log(`rendered ${device}/${locale}/${slide.id}.png (${W}x${H})`);
      }
    }
  }
} finally {
  rmSync(workDir, { recursive: true, force: true });
}
