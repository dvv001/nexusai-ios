/* ============================================================================
Layer 6.5: Chat-first Home, Sessions & Tool Cards (Nexus.chat) — Batch E
One chat mouth as home (Minis-style): conversation stream with visible
tool/VM cards, titled resumable sessions, drawer session list.
Storage: NEW key only ('nexusai_sessions_v1'); never touches squads /
skills / MCP / instructions / API keys, so restore packs stay valid.
Evidence blocks in agent output render as tool cards; the raw text is
preserved verbatim inside the expandable card (evidence discipline).
============================================================================ */
(function (global) {
'use strict';

const Nexus = (global.Nexus = global.Nexus || {});
const { util, state} = Nexus;
const LB = String.fromCharCode(12304);
const RB = String.fromCharCode(12305);

const SESSIONS_KEY = 'nexusai_sessions_v1';
const MAX_SESSIONS = 50;
const MAX_TURNS_PER_SESSION = 60;
const MAX_STORED_OUTPUT = 20000; // chars per agent output kept for resume
const CONTEXT_TURNS = 3; // prior turns folded into a resumed task

let sessions = [];
let currentId = null;
let liveTurn = null; // { el, agentEls: Map, task} while a run is executing
let hooks = { onOpenAgent: null, onToast: null, onSwitchSquad: null};

const $ = (id) => document.getElementById(id);

/* ===== Session storage ===== */
function loadSessions() {
try {
const raw = global.localStorage.getItem(SESSIONS_KEY);
const arr = raw? JSON.parse(raw): [];
sessions = Array.isArray(arr)? arr.filter((s) => s && s.id && Array.isArray(s.turns)): [];
} catch (_) { sessions = [];}
sessions.sort((a, b) => (b.updatedAt || 0) - (a.updatedAt || 0));
}

function saveSessions() {
sessions.sort((a, b) => (b.updatedAt || 0) - (a.updatedAt || 0));
if (sessions.length > MAX_SESSIONS) sessions = sessions.slice(0, MAX_SESSIONS);
try {
global.localStorage.setItem(SESSIONS_KEY, JSON.stringify(sessions));
} catch (_) {
// Quota: drop oldest half and retry once; chat history must never
// break the run itself.
try {
sessions = sessions.slice(0, Math.ceil(sessions.length / 2));
global.localStorage.setItem(SESSIONS_KEY, JSON.stringify(sessions));
} catch (__) { /* give up silently */}
}
}

function currentSession() {
return sessions.find((s) => s.id === currentId) || null;
}

function makeTitle(task) {
const t = String(task || '').replace(/\s+/g, ' ').trim();
return t.length > 28? t.slice(0, 28) + '…': (t || '新对话');
}

function newSession() {
currentId = null;
liveTurn = null;
renderStream();
renderSessionList();
}

function ensureSession(firstTask) {
let s = currentSession();
if (!s) {
s = {
id: util.uid('sess'),
title: makeTitle(firstTask),
squadId: state.activeSquadId || '',
createdAt: Date.now(),
updatedAt: Date.now(),
turns: []
};
sessions.unshift(s);
currentId = s.id;
}
return s;
}

/* ===== Resume context =====
The engine is stateless per run, so resuming folds the last few turns
(task + each agent's output tail) into the next task text. Only applied
to user-typed sends (ui.js decides); injected/scheduled tasks never get
a prefix, so automation stays clean. */
function contextPrefix() {
const s = currentSession();
if (!s ||!s.turns.length) return '';
const recent = s.turns.slice(-CONTEXT_TURNS);
const parts = recent.map((turn, i) => {
const outs = (turn.agents || [])
.filter((a) => a.output)
.map((a) => LB + a.name + RB + String(a.output).slice(-1200))
.join('\n');
return `第${i + 1}轮用户：${turn.task}\n${outs}`;
});
return `（以下是本对话之前的上下文，请接着聊，不要重复已完成的工作）\n${parts.join('\n---\n')}\n（上下文结束）\n\n用户的新消息：\n`;
}

/* ===== Tool-card parsing from evidence blocks =====
Engine/native resolvers embed results as:
<body>
(no closing evidence marker)
... /...
We render each as a compact card; body stays verbatim in <details>. */
const EV_RE = new RegExp(
LB + '(MCP 结果|Kitesurf 抓取|技能：)([^' + RB + ']*)' + RB +
'([\\s\\S]*?)' + LB + '/证据' + RB, 'g');
const EV_FAIL_RE = new RegExp(LB + 'MCP 调用 ([^' + RB + ']*)' + RB, 'g');

function toolKind(serverTool) {
const t = String(serverTool || '');
if (/shell_exec/.test(t)) return 'terminal';
if (/browser/.test(t)) return 'browser';
if (/calendar|reminders/.test(t)) return 'calendar';
if (/speak|listen/.test(t)) return 'voice';
return 'tool';
}

function shellSummary(body) {
// shell_exec body is usually the JSON result (maybe pretty-printed).
const m = String(body || '').match(/\{[\s\S]*\}/);
if (!m) return null;
try {
const j = JSON.parse(m[0]);
const r = j && (j.data || j.result || j);
if (!r || typeof r!== 'object') return null;
const stdout = String(r.stdout || '');
const stderr = String(r.stderr || '');
const tail = (stdout || stderr).trim().split('\n').slice(-6).join('\n');
return {
command: r.command || '',
exitCode: r.exitCode!= null? r.exitCode: (r.exit_code!= null? r.exit_code: null),
durationMs: r.durationMs!= null? r.durationMs: null,
timedOut: Boolean(r.timedOut),
tail
};
} catch (_) { return null;}
}

const COMMAND_LABELS = {
'apple-weather': '获取当前天气', 'apple-calendar': '日历',
'apple-reminders': '提醒事项', 'apple-contacts': '通讯录',
'apple-clipboard': '剪贴板', 'apple-photos': '照片',
'apple-location': '定位', 'apple-maps': '地图', 'apple-music': '音乐',
'apple-speak': '朗读', 'apple-listen': '语音识别',
'apple-vision': '视觉识别', 'apple-alarm': '闹钟',
'apple-bluetooth': '蓝牙', 'apple-health': '健康',
'apple-home': '家庭', 'apple-nfc': 'NFC', 'ffmpeg': '视频处理',
'minis-browser-use': '浏览器', 'apple-drive': '网盘',
'nexus-proxy': '代理'
};

function toolCardHtml(kindLabel, serverTool, body) {
const kind = toolKind(serverTool);
const name = String(serverTool || '').trim() || kindLabel;
let label = '';
let meta = '';
let tail = '';
if (kind === 'terminal') {
const s = shellSummary(body);
if (s) {
const token = String(s.command || '').trim().split(/\s+/)[0];
label = COMMAND_LABELS[token] || '';
const bits = [];
if (s.durationMs!= null) bits.push((s.durationMs / 1000).toFixed(1) + 's');
if (s.exitCode!= null && s.exitCode!== 0) bits.push('exit ' + s.exitCode);
if (s.timedOut) bits.push('超时');
meta = bits.join(' · ');
tail = (s.command? '$ ' + s.command + '\n': '') + s.tail;
if (!label) label = s.command? '$ ' + s.command: name;
}
}
if (!label) label = name;
if (!tail) {
tail = String(body || '').trim().split('\n').slice(-4).join('\n').slice(0, 600);
}
const icon = { terminal: '终端', browser: '浏览器', calendar: '日历', voice: '语音', tool: '工具'}[kind];
// Minis-style: pill head + output tail always visible inline in the
// chat stream; verbatim evidence body expands via <details>.
return `<div class="tool-card tool-${kind}">` +
`<details class="tool-card-details">` +
`<summary class="tool-card-head"><span class="tool-card-kind">${icon}</span>` +
`<span class="tool-card-label truncate">${util.escHtml(label)}</span>` +
(meta? `<span class="tool-card-meta">${util.escHtml(meta)}</span>`: '') +
`<span class="tool-card-expand">证据</span></summary>` +
`<pre class="tool-card-body">${util.escHtml(String(body || '').trim())}</pre></details>` +
(tail? `<pre class="tool-card-tail">${util.escHtml(tail)}</pre>`: '') +
`</div>`;
}

function renderAgentBody(output) {
const text = String(output || '');
if (!text) return '';
let html = '';
let last = 0;
let m;
EV_RE.lastIndex = 0;
const segments = [];
while ((m = EV_RE.exec(text))!== null) {
if (m.index > last) segments.push({ ev: false, text: text.slice(last, m.index)});
segments.push({ ev: true, label: m[1], name: m[2], body: m[3]});
last = m.index + m[0].length;
}
if (last < text.length) segments.push({ ev: false, text: text.slice(last)});
for (const seg of segments) {
if (seg.ev) {
html += toolCardHtml(seg.label, seg.name, seg.body);
} else {
const prose = seg.text.replace(EV_FAIL_RE, (whole, inner) =>
`\n[工具调用失败：${inner}]\n`).trim();
if (prose) html += `<div class="chat-prose safe-wrap">${util.escHtml(prose)}</div>`;
}
}
return html;
}

/* ===== Stream rendering ===== */
function fmtTime(ts) {
const d = new Date(ts || Date.now());
const now = new Date();
const sameDay = d.toDateString() === now.toDateString();
const hm = d.toTimeString().slice(0, 5);
return sameDay? hm: `${d.getMonth() + 1}月${d.getDate()}日 ${hm}`;
}

function agentBlockHtml(ag) {
const meta = ag.status === 'running'? '运行中…'
: ag.status === 'error'? '出错'
: ag.status === 'done'
? `${((ag.latencyMs || 0) / 1000).toFixed(1)}s · ${ag.tokens || 0} tok`
: '';
return `<div class="chat-agent-head">` +
`<span class="chat-agent-name truncate">${util.escHtml(ag.name || '')}</span>` +
`<span class="chat-agent-meta">${util.escHtml(meta)}</span></div>` +
`<div class="chat-agent-body">${renderAgentBody(ag.output) ||
(ag.status === 'running'? '<div class="chat-typing"><span></span><span></span><span></span></div>': '')}</div>`;
}

function turnHtml(turn) {
const agents = (turn.agents || []).map((ag) =>
`<div class="chat-agent" data-chat-agent="${util.escHtml(ag.id || ag.name || '')}">${agentBlockHtml(ag)}</div>`
).join('');
const foot = turn.tokens
? `<div class="chat-turn-foot">本轮 ${Number(turn.tokens).toLocaleString()} tok · ${fmtTime(turn.at)}</div>`: '';
return `<div class="chat-turn">` +
`<div class="chat-user"><div class="chat-user-bubble safe-wrap">${util.escHtml(turn.task)}</div></div>` +
agents + foot + `</div>`;
}

function renderStream() {
const box = $('chatStream');
if (!box) return;
const s = currentSession();
if (!s ||!s.turns.length) {
box.innerHTML = `<div class="chat-empty">
<div class="chat-empty-title">想让编队做什么？</div>
<div class="chat-empty-sub">在下方输入任务即可。代理跑命令、查天气、开浏览器时，过程会以卡片形式出现在这里，看得见虚拟机在干活。</div>
</div>`;
return;
}
box.innerHTML = s.turns.map(turnHtml).join('');
scrollToBottom(false);
}

function scrollToBottom(smooth) {
const box = $('chatStream');
if (!box) return;
requestAnimationFrame(() => {
box.scrollTo({ top: box.scrollHeight, behavior: smooth? 'smooth': 'auto'});
});
}

/* ===== Live turn (during a run) ===== */
function beginTurn(task) {
const s = ensureSession(task);
const box = $('chatStream');
if (!box) return;
const empty = box.querySelector('.chat-empty');
if (empty) empty.remove();
const el = document.createElement('div');
el.innerHTML = turnHtml({ task, at: Date.now(), agents: [], tokens: 0});
const turnEl = el.firstElementChild;
box.appendChild(turnEl);
liveTurn = { el: turnEl, task, sessionId: s.id, agentEls: {}};
scrollToBottom(true);
renderSessionList();
}

function updateAgent(ag) {
if (!liveTurn ||!ag) return;
let el = liveTurn.agentEls[ag.id];
if (!el) {
el = document.createElement('div');
el.className = 'chat-agent';
el.setAttribute('data-chat-agent', ag.id);
liveTurn.el.appendChild(el);
liveTurn.agentEls[ag.id] = el;
}
// While streaming, show raw tail cheaply; full card render on status change.
if (ag.status === 'running' && ag.output) {
const body = el.querySelector('.chat-agent-body');
if (body && el.dataset.rendered!== 'stream') {
el.innerHTML = agentBlockHtml({...ag, output: ''});
el.dataset.rendered = 'stream';
}
const b = el.querySelector('.chat-agent-body');
if (b) b.innerHTML = `<div class="chat-prose safe-wrap">${util.escHtml(String(ag.output).slice(-1500))}</div>`;
} else {
el.innerHTML = agentBlockHtml(ag);
el.dataset.rendered = ag.status;
}
scrollToBottom(false);
}

function finishTurn() {
if (!liveTurn) return;
const s = sessions.find((x) => x.id === liveTurn.sessionId) || ensureSession(liveTurn.task);
const agents = state.agents
.filter((a) => a.output || a.status === 'error')
.map((a) => ({
id: a.id, name: a.name, role: a.role, status: a.status,
output: String(a.output || '').slice(0, MAX_STORED_OUTPUT),
tokens: a.tokens || 0, latencyMs: a.latencyMs || 0
}));
if (!agents.length) {
      // Run never started (no key / blocked / empty): drop live bubble.
      if (liveTurn.el) liveTurn.el.remove();
      liveTurn = null;
      renderStream();
      renderSessionList();
      return;
    }
    const tokens = agents.reduce((sum, a) => sum + (a.tokens || 0), 0);
s.turns.push({ task: liveTurn.task, at: Date.now(), agents, tokens});
if (s.turns.length > MAX_TURNS_PER_SESSION) {
s.turns = s.turns.slice(-MAX_TURNS_PER_SESSION);
}
s.updatedAt = Date.now();
s.squadId = state.activeSquadId || s.squadId;
liveTurn = null;
saveSessions();
renderStream();
renderSessionList();
}

/* ===== Drawer session list ===== */
function renderSessionList(filter) {
const list = $('sessionList');
if (!list) return;
const q = String(filter || '').trim().toLowerCase();
const rows = sessions.filter((s) => {
if (!q) return true;
if (String(s.title).toLowerCase().includes(q)) return true;
return s.turns.some((t) => String(t.task).toLowerCase().includes(q));
});
if (!rows.length) {
list.innerHTML = `<div class="drawer-empty">${q? '没有匹配的对话': '暂无对话记录'}</div>`;
return;
}
list.innerHTML = rows.map((s) => {
const sq = state.squads.find((x) => x.id === s.squadId);
const sub = `${fmtTime(s.updatedAt)} · ${s.turns.length} 轮${sq? ' · ' + util.stripDecor(sq.name): ''}`;
return `<div class="session-row${s.id === currentId? ' active': ''}" data-session-id="${util.escHtml(s.id)}">
<button type="button" class="session-main" data-open-session="${util.escHtml(s.id)}">
<span class="session-title truncate">${util.escHtml(s.title)}</span>
<span class="session-sub truncate">${util.escHtml(sub)}</span>
</button>
<button type="button" class="session-del" data-del-session="${util.escHtml(s.id)}" aria-label="删除对话">✕</button>
</div>`;
}).join('');
}

function openSession(id) {
const s = sessions.find((x) => x.id === id);
if (!s) return false;
currentId = s.id;
liveTurn = null;
renderStream();
renderSessionList(($('sessionSearch') || {}).value);
// Resume with the squad the conversation used, when it still exists.
if (s.squadId && s.squadId!== state.activeSquadId && hooks.onSwitchSquad) {
hooks.onSwitchSquad(s.squadId);
}
return true;
}

function deleteSession(id) {
sessions = sessions.filter((s) => s.id!== id);
if (currentId === id) { currentId = null; renderStream();}
saveSessions();
renderSessionList(($('sessionSearch') || {}).value);
}

function init(h) {
hooks = Object.assign(hooks, h || {});
loadSessions();
// Reopen the most recent conversation so history is visible on launch
// and the user can continue where they left off.
if (sessions.length) currentId = sessions[0].id;
renderStream();
renderSessionList();
}

Nexus.chat = {
init, newSession, openSession, deleteSession, renderSessionList,
renderStream, beginTurn, updateAgent, finishTurn, contextPrefix,
currentSessionId: () => currentId,
hasTurns: () => { const s = currentSession(); return Boolean(s && s.turns.length);}
};
})(window);
