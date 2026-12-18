#!/usr/bin/env node
/**
 * WorkBuddy / CodeBuddy 本地会话列表（纯本地文件读取，不联网、不打印令牌）
 *
 * 会话列表分散在三处本地文件中，本脚本把它们合并成一张表：
 *   1) 桌面端会话：~/.local/share/CodeBuddyExtension/Data/<账号>/CodeBuddyIDE/<账号>/history/<工作区ID>/index.json
 *        -> conversations[]：{ id, type, name, createdAt, lastMessageAt }
 *        同一目录下的 <会话ID>/index.json -> { messages[], requests[] }（消息条数）
 *   2) 桌面端会话元数据：~/.config/CodeBuddy CN/codebuddy-sessions.vscdb 的 session:<会话ID>
 *        -> { title, status, cwd, userId, createdAt, updatedAt }
 *   3) CLI 会话：~/.codebuddy/projects/<项目>/<会话ID>.jsonl
 *        -> 每行一条事件，首条 user 文本作为标题，cwd / 时间线来自内容
 *
 * 工作区 ID -> 项目名：从 Logs/CodeBuddyIDE/<日期>/<项目名>__<工作区ID>.log 反查；
 * Data/default 下的 base64 目录名会解码为项目路径。
 *
 * 用法：node sessions.mjs [--json] [--limit N] [--max-msg N]
 */
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { DatabaseSync } from "node:sqlite";

const HOME = os.homedir();
const EXT_ROOT = path.join(HOME, ".local", "share", "CodeBuddyExtension", "Data");
const CLI_ROOT = path.join(HOME, ".codebuddy", "projects");
const VSCDB = path.join(HOME, ".config", "CodeBuddy CN", "codebuddy-sessions.vscdb");

const args = process.argv.slice(2);
const opt = (name, dflt) => {
  const i = args.indexOf(name);
  return i > -1 && args[i + 1] ? Number(args[i + 1]) : dflt;
};
const asJson = args.includes("--json");
const limit = opt("--limit", 0);
const maxMsg = opt("--max-msg", 0);

const fmt = (ms) => {
  if (!ms) return "-";
  const d = new Date(Number(ms));
  if (Number.isNaN(d.getTime())) return "-";
  const p = (n) => String(n).padStart(2, "0");
  return `${d.getFullYear()}-${p(d.getMonth() + 1)}-${p(d.getDate())} ${p(d.getHours())}:${p(d.getMinutes())}`;
};
const clip = (s, n) => (s ? String(s).replace(/\s+/g, " ").trim().slice(0, n) : "");

/* ---------- 工作区 ID -> 项目名 ---------- */
const wsNames = new Map();
(function scanLogs() {
  const dir = path.join(HOME, ".local", "share", "CodeBuddyExtension", "Logs", "CodeBuddyIDE");
  if (!fs.existsSync(dir)) return;
  for (const day of fs.readdirSync(dir)) {
    const dayDir = path.join(dir, day);
    let files = [];
    try { files = fs.readdirSync(dayDir); } catch { continue; }
    for (const f of files) {
      const m = /^(.*)__([0-9a-f]{32})\.log$/.exec(f);
      if (m && !wsNames.has(m[2])) wsNames.set(m[2], m[1]);
    }
  }
})();

function wsLabel(wsId, defaultProjectDir) {
  if (wsNames.has(wsId)) return wsNames.get(wsId);
  if (defaultProjectDir) {
    try {
      const decoded = Buffer.from(defaultProjectDir, "base64").toString("utf8");
      if (/^[\x20-\x7e\u4e00-\u9fa5/\\:]+$/.test(decoded) && decoded.includes("/")) return decoded;
    } catch { /* 忽略 */ }
  }
  return wsId.slice(0, 8);
}

/* ---------- 1) 桌面端会话列表 ---------- */
const sessions = new Map(); // key = conversationId
function slot(id) {
  let s = sessions.get(id);
  if (!s) {
    s = { id, source: "desktop", account: "", project: "", type: "chat", title: "", cwd: "", status: "", msgs: null, created: 0, last: 0 };
    sessions.set(id, s);
  }
  return s;
}

function scanDesktop() {
  if (!fs.existsSync(EXT_ROOT)) return 0;
  let idx = 0;
  for (const account of fs.readdirSync(EXT_ROOT)) {
    const ideDir = path.join(EXT_ROOT, account, "CodeBuddyIDE");
    if (!fs.existsSync(ideDir)) continue;
    for (const profile of fs.readdirSync(ideDir)) {
      const histDir = path.join(ideDir, profile, "history");
      if (!fs.existsSync(histDir)) continue;
      for (const wsId of fs.readdirSync(histDir)) {
        const wsDir = path.join(histDir, wsId);
        const indexFile = path.join(wsDir, "index.json");
        if (!fs.existsSync(indexFile)) continue;
        let data;
        try { data = JSON.parse(fs.readFileSync(indexFile, "utf8")); } catch { continue; }
        if (!Array.isArray(data.conversations)) continue;
        idx++;
        const project = wsLabel(wsId, profile !== account ? profile : "");
        for (const c of data.conversations) {
          if (!c.id) continue;
          const s = slot(c.id);
          s.account = account;
          s.project = project;
          s.wsId = wsId;
          if (c.type) s.type = c.type;
          if (c.name) s.title = c.name;
          if (c.createdAt) s.created = Date.parse(c.createdAt) || 0;
          if (c.lastMessageAt) s.last = Date.parse(c.lastMessageAt) || 0;
          iconv(c.id, wsDir, s);
        }
      }
    }
  }
  return idx;
}

function iconv(convId, wsDir, s) {
  const f = path.join(wsDir, convId, "index.json");
  if (!fs.existsSync(f)) return;
  try {
    const d = JSON.parse(fs.readFileSync(f, "utf8"));
    if (Array.isArray(d.messages)) {
      s.msgs = maxMsg > 0 ? Math.min(d.messages.length, maxMsg) : d.messages.length;
    }
  } catch { /* 忽略 */ }
}

/* ---------- 2) 桌面端元数据（标题/状态） ---------- */
function scanVscdb() {
  if (!fs.existsSync(VSCDB)) return 0;
  let db;
  try { db = new DatabaseSync(VSCDB, { readOnly: true }); } catch { return 0; }
  let rows = [];
  try { rows = db.prepare("SELECT key, value FROM ItemTable WHERE key LIKE 'session:%'").all(); } catch { rows = []; }
  try { db.close(); } catch { /* 忽略 */ }
  for (const r of rows) {
    let j;
    try { j = JSON.parse(String(r.value)); } catch { continue; }
    const id = j.conversationId || String(r.key).slice("session:".length);
    const s = slot(id);
    s.source = "desktop";
    if (j.title) s.title = j.title;
    if (j.cwd) s.cwd = j.cwd;
    if (j.status) s.status = j.status;
    if (j.createdAt && !s.created) s.created = j.createdAt;
    if (j.updatedAt) s.last = Math.max(s.last, j.updatedAt);
  }
  return rows.length;
}

/* ---------- 3) CLI 会话（~/.codebuddy/projects） ---------- */
function scanCli() {
  if (!fs.existsSync(CLI_ROOT)) return 0;
  let n = 0;
  for (const proj of fs.readdirSync(CLI_ROOT)) {
    const projDir = path.join(CLI_ROOT, proj);
    let files = [];
    try { files = fs.readdirSync(projDir); } catch { continue; }
    for (const f of files) {
      if (!f.endsWith(".jsonl")) continue;
      const full = path.join(projDir, f);
      const id = f.replace(/\.jsonl$/, "");
      const existing = sessions.get(id);
      if (existing && existing.source === "desktop") continue; // 桌面端已有，不重复
      try {
        const txt = fs.readFileSync(full, "utf8");
        const st = fs.statSync(full);
        let firstUser = "";
        let cwd = "";
        let count = 0;
        let first = 0;
        for (const line of txt.split("\n")) {
          if (!line.trim()) continue;
          count++;
          let ev; try { ev = JSON.parse(line); } catch { continue; }
          if (!cwd && ev.cwd) cwd = ev.cwd;
          if (!first && ev.timestamp) first = ev.timestamp;
          if (!firstUser && ev.type === "message" && ev.role === "user") {
            const part = Array.isArray(ev.content) ? ev.content.find((x) => x.type === "input_text") : null;
            if (part && part.text && !part.text.startsWith("/")) firstUser = part.text;
          }
        }
        const s = slot(id);
        s.source = "cli";
        s.project = cwd || proj;
        s.cwd = cwd;
        s.title = firstUser || "(无标题)";
        s.msgs = maxMsg > 0 ? Math.min(count, maxMsg) : count;
        s.created = first || Math.round(st.birthtimeMs);
        s.last = Math.round(st.mtimeMs);
        s.size = st.size;
        n++;
      } catch { /* 忽略 */ }
    }
  }
  return n;
}

/* ---------- 主流程 ---------- */
const wsCount = scanDesktop();
const metaCount = scanVscdb();
const cliCount = scanCli();

let list = [...sessions.values()].sort((a, b) => b.last - a.last || b.created - a.created);
if (limit > 0) list = list.slice(0, limit);

if (asJson) {
  console.log(JSON.stringify({
    counts: { workspaces: wsCount, desktopMeta: metaCount, cliSessions: cliCount, total: list.length },
    sessions: list,
  }, null, 2));
  process.exit(0);
}

console.log("== WorkBuddy / CodeBuddy 本地会话列表（读本机文件，无联网）==");
console.log(`扫描：工作区索引 ${wsCount} 个 · 桌面元数据 ${metaCount} 条 · CLI 会话 ${cliCount} 个`);
console.log(`合计会话：${list.length}\n`);
console.log("最近活动        | 来源    | 项目                     | 会话ID                                   | 消息 | 标题");
console.log("-".repeat(140));
for (const s of list) {
  const time = fmt(s.last).padEnd(15);
  const src = s.source.padEnd(7);
  const proj = clip(s.project, 24).padEnd(24);
  const id = (s.id.length > 40 ? s.id.slice(0, 40) : s.id).padEnd(40);
  const msgs = (s.msgs == null ? "-" : String(s.msgs)).padEnd(4);
  const title = clip(s.title, 40) || "(无标题)";
  console.log(`${time} | ${src} | ${proj} | ${id} | ${msgs} | ${title}`);
}
