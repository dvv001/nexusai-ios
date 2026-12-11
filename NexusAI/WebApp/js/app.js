/* NexusAI single-agent UI (Minis-style). */
(function (global) {
  'use strict';
  const Nexus = (global.Nexus = global.Nexus || {});
  const { state, util, store } = Nexus;
  const $ = (id) => document.getElementById(id);

  /* ===== Sessions ===== */
  let sessions = [];
  let currentId = null;
  const MAX_SESSIONS = 50;

  function loadSessions() {
    const arr = store.ls.getJson(store.SESSIONS_KEY, []);
    sessions = (Array.isArray(arr) ? arr : [])
      .filter((s) => s && s.id)
      .map((s) => ({
        id: s.id,
        title: s.title || '新对话',
        createdAt: s.createdAt || Date.now(),
        updatedAt: s.updatedAt || s.createdAt || Date.now(),
        // Heal broken tool_call/tool pairing from older builds or
        // aborted turns so a damaged session can continue.
        messages: Nexus.agent.sanitizeHistory(
          Array.isArray(s.messages) ? s.messages : legacyMessages(s))
      }));
    sessions.sort((a, b) => b.updatedAt - a.updatedAt);
  }
  // Old multi-agent sessions stored turns; surface them read-only-ish as
  // plain user/assistant text so history is not lost or crashing.
  function legacyMessages(s) {
    const out = [];
    for (const t of s.turns || []) {
      if (t && t.task) out.push({ role: 'user', content: String(t.task) });
      const text = t && (t.finalText || t.output || t.summary);
      if (text) out.push({ role: 'assistant', content: String(text).slice(0, 4000) });
    }
    return out;
  }
  function saveSessions() {
    sessions.sort((a, b) => b.updatedAt - a.updatedAt);
    if (sessions.length > MAX_SESSIONS) sessions = sessions.slice(0, MAX_SESSIONS);
    store.ls.setJson(store.SESSIONS_KEY, sessions);
  }
  function currentSession() {
    return sessions.find((s) => s.id === currentId) || null;
  }
  function ensureSession(firstText) {
    let s = currentSession();
    if (!s) {
      s = {
        id: util.uid('sess'),
        title: String(firstText || '新对话').replace(/\s+/g, ' ').trim().slice(0, 28) || '新对话',
        createdAt: Date.now(), updatedAt: Date.now(), messages: []
      };
      sessions.unshift(s);
      currentId = s.id;
    }
    return s;
  }

  /* ===== Mini markdown ===== */
  function mdToHtml(md) {
    const lines = String(md || '').split('\n');
    let html = '';
    let inCode = false;
    let codeBuf = [];
    let listType = null;
    const inline = (s) => util.escHtml(s)
      .replace(/`([^`]+)`/g, '<code>$1</code>')
      .replace(/\*\*([^*]+)\*\*/g, '<strong>$1</strong>');
    const closeList = () => { if (listType) { html += '</' + listType + '>'; listType = null; } };
    for (const line of lines) {
      if (/^\s*```/.test(line)) {
        if (inCode) {
          html += '<pre><code>' + util.escHtml(codeBuf.join('\n')) + '</code></pre>';
          codeBuf = []; inCode = false;
        } else { closeList(); inCode = true; }
        continue;
      }
      if (inCode) { codeBuf.push(line); continue; }
      const h = line.match(/^(#{1,3})\s+(.*)$/);
      const ul = line.match(/^\s*[-*]\s+(.*)$/);
      const ol = line.match(/^\s*\d+[.、]\s+(.*)$/);
      if (h) {
        closeList();
        const lvl = h[1].length;
        html += '<h' + lvl + '>' + inline(h[2]) + '</h' + lvl + '>';
      } else if (ul || ol) {
        const want = ul ? 'ul' : 'ol';
        if (listType !== want) { closeList(); html += '<' + want + '>'; listType = want; }
        html += '<li>' + inline((ul || ol)[1]) + '</li>';
      } else if (line.trim()) {
        closeList();
        html += '<p>' + inline(line) + '</p>';
      } else {
        closeList();
      }
    }
    if (inCode) html += '<pre><code>' + util.escHtml(codeBuf.join('\n')) + '</code></pre>';
    closeList();
    return html;
  }

  /* ===== Rendering ===== */
  const stream = $('chatStream');
  function scrollBottom() { stream.scrollTop = stream.scrollHeight; }

  function renderEmpty() {
    stream.innerHTML = '<div class="empty-hint">✦<br>问我任何事，我会自己调工具去做。<br>试试「今天天气」</div>';
  }
  function userBubble(text) {
    const d = document.createElement('div');
    d.className = 'msg-user';
    d.innerHTML = '<div class="bubble"></div>';
    d.firstChild.textContent = text;
    stream.appendChild(d);
    scrollBottom();
    return d;
  }
  function assistantBlock() {
    const d = document.createElement('div');
    d.className = 'msg-assistant';
    d.innerHTML = '<div class="assistant-name"><span class="spark">✦</span>NexusAI</div>' +
      '<div class="tool-zone"></div><div class="assistant-body"></div>';
    stream.appendChild(d);
    scrollBottom();
    return {
      el: d,
      toolZone: d.querySelector('.tool-zone'),
      body: d.querySelector('.assistant-body')
    };
  }
  const TERMINAL_ICON = '<svg viewBox="0 0 24 24" width="18" height="18" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><rect x="3" y="4" width="18" height="16" rx="3"/><path d="M7 9l3 3-3 3M13 15h4"/></svg>';
  function toolPill(zone, title) {
    const wrap = document.createElement('div');
    const pill = document.createElement('button');
    pill.className = 'tool-pill running';
    pill.innerHTML = '<span class="ticon">' + TERMINAL_ICON + '</span>' +
      '<span class="ttitle"></span><span class="tdur"></span>';
    pill.querySelector('.ttitle').textContent = title;
    const detail = document.createElement('pre');
    detail.className = 'tool-detail hidden';
    pill.addEventListener('click', () => detail.classList.toggle('hidden'));
    wrap.appendChild(pill);
    wrap.appendChild(detail);
    zone.appendChild(wrap);
    scrollBottom();
    return {
      done(ms, ok, detailText) {
        pill.classList.remove('running');
        if (!ok) pill.classList.add('failed');
        pill.querySelector('.tdur').textContent =
          ms >= 1000 ? (ms / 1000).toFixed(ms >= 10000 ? 0 : 1) + 's' : ms + 'ms';
        detail.textContent = String(detailText || '').slice(0, 8000);
      }
    };
  }

  function renderSession() {
    const s = currentSession();
    $('sessionTitle').textContent = s ? s.title : '新对话';
    stream.innerHTML = '';
    if (!s || !s.messages.length) { renderEmpty(); updateCtxLine(); return; }
    let block = null;
    for (const m of s.messages) {
      if (m.role === 'user') { userBubble(m.content); block = null; }
      else if (m.role === 'assistant') {
        if (!block) block = assistantBlock();
        if (m.tool_calls) {
          for (const tc of m.tool_calls) {
            let title = tc.function.name;
            try { title = JSON.parse(tc.function.arguments || '{}').tool_title || title; } catch (_) {}
            const p = toolPill(block.toolZone, title);
            p.done(0, true, '');
            p.el = null;
          }
        }
        if (m.content) block.body.innerHTML = mdToHtml(m.content);
      } else if (m.role === 'tool' && block) {
        const details = block.toolZone.querySelectorAll('.tool-detail');
        const last = details[details.length - 1];
        if (last && !last.textContent) last.textContent = String(m.content || '').slice(0, 8000);
      }
    }
    scrollBottom();
    updateCtxLine();
  }

  function renderSessionList() {
    const list = $('sessionList');
    list.innerHTML = '';
    for (const s of sessions) {
      const item = document.createElement('div');
      item.className = 'session-item' + (s.id === currentId ? ' active' : '');
      const when = new Date(s.updatedAt);
      const timeStr = (when.getMonth() + 1) + '/' + when.getDate() + ' ' +
        String(when.getHours()).padStart(2, '0') + ':' + String(when.getMinutes()).padStart(2, '0');
      item.innerHTML = '<div class="st"><div class="stitle"></div><div class="stime">' + timeStr + '</div></div>' +
        '<button class="sdel" aria-label="删除">×</button>';
      item.querySelector('.stitle').textContent = s.title;
      item.addEventListener('click', () => {
        currentId = s.id;
        closeDrawer();
        renderSession();
      });
      item.querySelector('.sdel').addEventListener('click', (e) => {
        e.stopPropagation();
        sessions = sessions.filter((x) => x.id !== s.id);
        if (currentId === s.id) currentId = null;
        saveSessions();
        renderSessionList();
        renderSession();
      });
      list.appendChild(item);
    }
  }

  /* ===== Context usage line ===== */
  function updateCtxLine(extraTokens) {
    const s = currentSession();
    let tokens = extraTokens || 0;
    if (s) {
      for (const m of s.messages) tokens += util.estimateTokens(m.content || '');
    }
    tokens += util.estimateTokens(Nexus.agent.systemPrompt());
    const win = store.contextWindow(state.api.model);
    const pct = Math.min(100, Math.round(tokens / win * 100));
    $('ctxLine').textContent = '上下文已用 ' + pct + '% · ' +
      util.fmtTokens(tokens) + ' / ' + util.fmtTokens(win);
  }

  /* ===== Floating terminal ===== */
  let termTimer = null;
  let termStartedAt = 0;
  let termSuppressed = false;
  function termShow(cmd) {
    if (termSuppressed) return;
    const f = $('termFloat');
    $('termTitle').textContent = '$ ' + cmd;
    $('termBody').textContent = '';
    f.classList.remove('hidden');
    positionTerm();
    termStartedAt = Date.now();
    clearInterval(termTimer);
    termTimer = setInterval(() => {
      $('termElapsed').textContent = ((Date.now() - termStartedAt) / 1000).toFixed(1) + 's';
    }, 100);
  }
  function termDone(text) {
    clearInterval(termTimer);
    $('termElapsed').textContent = ((Date.now() - termStartedAt) / 1000).toFixed(1) + 's';
    const lines = String(text || '').split('\n');
    $('termBody').textContent = lines.slice(-12).join('\n');
    positionTerm();
  }
  function positionTerm() {
    const wrap = $('composerWrap');
    const f = $('termFloat');
    f.style.bottom = (wrap.offsetHeight + 10) + 'px';
  }
  $('termClose').addEventListener('click', () => {
    $('termFloat').classList.add('hidden');
    termSuppressed = true; // stay closed for the rest of this turn
    clearInterval(termTimer);
  });

  /* ===== Toast / sheet ===== */
  let toastTimer = null;
  function toast(text) {
    const t = $('toast');
    t.textContent = text;
    t.classList.remove('hidden');
    clearTimeout(toastTimer);
    toastTimer = setTimeout(() => t.classList.add('hidden'), 2600);
  }
  function openSheet(rows) {
    const sheet = $('sheet');
    sheet.innerHTML = '';
    for (const row of rows) {
      const b = document.createElement('button');
      b.className = 'sheet-row' + (row.danger ? ' danger' : '');
      b.innerHTML = util.escHtml(row.label) +
        (row.sub ? '<span class="sub">' + util.escHtml(row.sub) + '</span>' : '');
      b.addEventListener('click', () => { closeSheet(); row.onTap(); });
      sheet.appendChild(b);
    }
    $('sheetScrim').classList.remove('hidden');
    sheet.classList.remove('hidden');
  }
  function closeSheet() {
    $('sheetScrim').classList.add('hidden');
    $('sheet').classList.add('hidden');
  }
  $('sheetScrim').addEventListener('click', closeSheet);

  /* ===== Drawer ===== */
  function openDrawer() {
    renderSessionList();
    $('drawerScrim').classList.remove('hidden');
    $('drawer').classList.remove('hidden');
  }
  function closeDrawer() {
    $('drawerScrim').classList.add('hidden');
    $('drawer').classList.add('hidden');
  }
  $('backBtn').addEventListener('click', showHome);
  $('drawerScrim').addEventListener('click', closeDrawer);
  $('newChatBtn').addEventListener('click', () => {
    currentId = null;
    closeDrawer();
    renderSession();
    $('missionTextarea').focus();
  });

  /* ===== Top-right menu / model / plus / slash ===== */
  $('menuBtn').addEventListener('click', () => {
    openSheet([
      { label: '新对话', onTap: () => { currentId = null; renderSession(); } },
      {
        label: '打开浏览器', sub: '接管/登录，登录态持久',
        onTap: async () => {
          try { await Nexus.native.call('browser', 'show', {}); }
          catch (e) { toast(e.message); }
        }
      },
      { label: '设置', onTap: openSettings }
    ]);
  });
  $('modelBtn').addEventListener('click', openSettings);
  $('plusBtn').addEventListener('click', () => {
    openSheet([
      {
        label: '打开浏览器', sub: '与 agent 共用标签页',
        onTap: async () => {
          try { await Nexus.native.call('browser', 'show', {}); }
          catch (e) { toast(e.message); }
        }
      },
      {
        label: '绑定外部文件夹', sub: '挂到沙盒 /var/external',
        onTap: async () => {
          try { await Nexus.native.call('workspace', 'pickFolder', {}); toast('已绑定，下次打开 App 生效'); }
          catch (e) { toast(e.message); }
        }
      },
      { label: '设置', onTap: openSettings }
    ]);
  });
  $('slashBtn').addEventListener('click', () => {
    const box = $('missionTextarea');
    openSheet([
      { label: '/天气', sub: '查今天天气', onTap: () => { box.value = '今天天气'; syncComposer(); box.focus(); } },
      { label: '/日程', sub: '看今天日程和提醒', onTap: () => { box.value = '看一下我今天的日程和提醒'; syncComposer(); box.focus(); } },
      { label: '/沙盒', sub: '看沙盒状态', onTap: () => { box.value = '在沙盒运行 uname -a 和 df -h，把结果告诉我'; syncComposer(); box.focus(); } }
    ]);
  });
  $('micBtn').addEventListener('click', async () => {
    // Voice input via native listen command in the sandbox.
    toast('听写中…说完稍等');
    try {
      const r = await Nexus.native.shell('apple-listen', 60);
      let text = '';
      try {
        const j = JSON.parse(String(r.stdout || '').trim().split('\n').pop());
        text = (j.data && (j.data.text || j.data.transcript)) || j.text || '';
      } catch (_) { text = String(r.stdout || '').trim(); }
      if (text) {
        const box = $('missionTextarea');
        box.value = text;
        syncComposer();
        box.focus();
      } else {
        toast('没听清，再试一次');
      }
    } catch (e) { toast('语音不可用：' + e.message); }
  });

  /* ===== Settings ===== */
  function openSettings() {
    closeDrawer();
    const preset = $('cfgPreset');
    preset.innerHTML = '';
    for (const [k, v] of Object.entries(store.PRESETS)) {
      const o = document.createElement('option');
      o.value = k; o.textContent = v.name;
      preset.appendChild(o);
    }
    const custom = document.createElement('option');
    custom.value = ''; custom.textContent = '自定义';
    preset.appendChild(custom);
    const match = Object.entries(store.PRESETS)
      .find(([, v]) => v.baseUrl === state.api.baseUrl);
    preset.value = match ? match[0] : '';
    $('cfgBaseUrl').value = state.api.baseUrl;
    $('cfgApiKey').value = state.api.apiKey;
    $('cfgModel').value = state.api.model;
    $('cfgStream').checked = state.api.stream;
    $('cfgSaved').textContent = '';
    $('settingsPage').classList.remove('hidden');
    refreshSandboxStatus();
    refreshSchedules();
  }
  $('settingsBtn').addEventListener('click', openSettings);
  $('settingsBack').addEventListener('click', () => $('settingsPage').classList.add('hidden'));
  $('cfgPreset').addEventListener('change', (e) => {
    const p = store.PRESETS[e.target.value];
    if (p) { $('cfgBaseUrl').value = p.baseUrl; $('cfgModel').value = p.model; }
  });
  $('cfgSave').addEventListener('click', () => {
    state.api.baseUrl = $('cfgBaseUrl').value.trim();
    state.api.apiKey = $('cfgApiKey').value.trim();
    state.api.model = $('cfgModel').value.trim();
    state.api.stream = $('cfgStream').checked;
    store.saveApi();
    $('cfgSaved').textContent = '已保存';
    paintModel();
    updateCtxLine();
  });
  async function refreshSandboxStatus() {
    const el = $('sandboxStatus');
    if (!Nexus.native.available) { el.textContent = '原生桥未注入（网页预览模式）'; return; }
    try {
      const st = await Nexus.native.call('workspace', 'folderStatus', {});
      el.textContent = '工作区 /var/nexus 已就绪' +
        (st && st.externalMounted ? '；外部文件夹已挂载 /var/external' : '；外部文件夹未绑定');
    } catch (e) {
      el.textContent = '沙盒状态读取失败：' + e.message;
    }
  }
  $('pickFolderBtn').addEventListener('click', async () => {
    try {
      await Nexus.native.call('workspace', 'pickFolder', {});
      toast('已绑定，下次打开 App 生效');
    } catch (e) { toast(e.message); }
  });
  async function refreshSchedules() {
    const el = $('scheduleList');
    if (!Nexus.native.available) { el.textContent = '—'; return; }
    try {
      const data = await Nexus.native.call('schedule', 'list', {});
      const items = (data && (data.schedules || data.items)) || (Array.isArray(data) ? data : []);
      if (!items.length) { el.textContent = '暂无。直接对我说「每天8点查天气」即可建。'; return; }
      el.innerHTML = '';
      for (const it of items) {
        const row = document.createElement('div');
        row.className = 'sched-row';
        const time = String(it.hour).padStart(2, '0') + ':' + String(it.minute).padStart(2, '0');
        row.innerHTML = '<span class="grow"></span><button class="del">删除</button>';
        row.querySelector('.grow').textContent = time + ' ' + (it.title || it.payload || '');
        row.querySelector('.del').addEventListener('click', async () => {
          try {
            await Nexus.native.call('schedule', 'delete', { id: it.id });
            refreshSchedules();
          } catch (e) { toast(e.message); }
        });
        el.appendChild(row);
      }
    } catch (e) {
      el.textContent = '读取失败：' + e.message;
    }
  }

  /* ===== Model paint ===== */
  function paintModel() {
    $('modelName').textContent = state.api.model || '未配置模型';
    $('modelDot').className = state.api.apiKey ? '' : 'off';
    $('modelDot').id = 'modelDot';
  }

  /* ===== Composer + send ===== */
  const box = $('missionTextarea');
  const sendBtn = $('runMissionBtn');
  function syncComposer() {
    box.style.height = 'auto';
    box.style.height = Math.min(box.scrollHeight, 120) + 'px';
    sendBtn.classList.toggle('ready', Boolean(box.value.trim()) && !state.isExecuting);
    sendBtn.classList.toggle('stop', state.isExecuting);
    positionTerm();
  }
  box.addEventListener('input', syncComposer);
  box.addEventListener('keydown', (e) => {
    if (e.key === 'Enter' && !e.shiftKey && !e.isComposing) {
      e.preventDefault();
      sendBtn.click();
    }
  });

  sendBtn.addEventListener('click', async () => {
    if (state.isExecuting) {
      if (state.abortCtrl) state.abortCtrl.abort();
      return;
    }
    const text = box.value.trim();
    if (!text) return;
    $('homePage').classList.add('hidden');
    box.value = '';
    const session = ensureSession(text);
    $('sessionTitle').textContent = session.title;
    const empty = stream.querySelector('.empty-hint');
    if (empty) empty.remove();
    userBubble(text);
    const block = assistantBlock();
    block.body.innerHTML = '<span class="typing">思考中…</span>';

    state.isExecuting = true;
    state.abortCtrl = new AbortController();
    termSuppressed = false;
    syncComposer();

    const pills = new Map();
    let pillSeq = 0;
    try {
      const history = session.messages.slice(-40);
      const result = await Nexus.agent.runTurn(text, history, {
        onText: (full) => {
          block.body.innerHTML = full ? mdToHtml(full) : '<span class="typing">思考中…</span>';
          scrollBottom();
        },
        onToolStart: ({ title }) => {
          pills.set(++pillSeq, toolPill(block.toolZone, title));
        },
        onToolDone: ({ ms, ok, detail }) => {
          const p = pills.get(pillSeq);
          if (p) p.done(ms, ok, detail);
        },
        onShellStart: (cmd) => termShow(cmd),
        onShellDone: (cmd, text2) => termDone(text2)
      });
      session.messages = session.messages.concat(result.messages);
      session.updatedAt = Date.now();
      saveSessions();
      if (result.finalText) block.body.innerHTML = mdToHtml(result.finalText);
    } catch (e) {
      if (e && e.name === 'AbortError') {
        block.body.innerHTML += '<div class="error-line">已停止</div>';
        session.messages.push({ role: 'user', content: text });
        session.updatedAt = Date.now();
        saveSessions();
      } else {
        block.body.innerHTML = '<div class="error-line">' + util.escHtml(e.message || String(e)) + '</div>';
        if (!state.api.apiKey) openSettings();
      }
    } finally {
      state.isExecuting = false;
      state.abortCtrl = null;
      syncComposer();
      updateCtxLine();
      scrollBottom();
    }
  });


  /* ===== Home: session list (Minis-style) ===== */
  const HOME_COLORS = [
    ['#dff5e3', '#1f9d4d'], ['#e8e8ea', '#6e6e73'], ['#f7ead9', '#b07a3f'],
    ['#e2ecfd', '#2f6fd6'], ['#fde6e6', '#d64545'], ['#efe6fb', '#7d4fc9']
  ];
  function sessionSummary(s) {
    for (let i = s.messages.length - 1; i >= 0; i--) {
      const m = s.messages[i];
      if ((m.role === 'assistant' || m.role === 'user') && m.content) {
        return String(m.content).replace(/[#*>`\-]/g, ' ').replace(/\s+/g, ' ').trim().slice(0, 60);
      }
    }
    return '暂无消息';
  }
  function relTime(ts) {
    const now = new Date(); const d = new Date(ts);
    const mins = Math.floor((now - d) / 60000);
    if (mins < 1) return '刚刚';
    if (mins < 60) return mins + ' 分钟前';
    const sameDay = d.toDateString() === now.toDateString();
    if (sameDay) return Math.floor(mins / 60) + ' 小时前';
    const y = new Date(now); y.setDate(now.getDate() - 1);
    if (d.toDateString() === y.toDateString()) return '昨天';
    if (now - d < 7 * 86400000) return '星期' + '日一二三四五六'[d.getDay()];
    return d.getDate() + '/' + (d.getMonth() + 1);
  }
  function groupOf(ts) {
    const now = new Date(); const d = new Date(ts);
    if (d.toDateString() === now.toDateString()) return '今天';
    const monday = new Date(now); monday.setHours(0, 0, 0, 0);
    monday.setDate(now.getDate() - ((now.getDay() + 6) % 7));
    if (d >= monday) return '本周';
    if (d.getFullYear() === now.getFullYear() && d.getMonth() === now.getMonth()) return '本月';
    return '更早';
  }
  function renderHome() {
    const q = ($('homeSearch').value || '').trim().toLowerCase();
    const list = $('homeList');
    list.innerHTML = '';
    const items = sessions.filter((s) => !q ||
      s.title.toLowerCase().includes(q) || sessionSummary(s).toLowerCase().includes(q));
    if (!items.length) {
      list.innerHTML = '<div class="home-empty">✦<br>' +
        (q ? '没有匹配的对话' : '还没有对话，点右下角开始') + '</div>';
      return;
    }
    let lastGroup = null;
    for (const s of items) {
      const g = groupOf(s.updatedAt);
      if (g !== lastGroup) {
        lastGroup = g;
        const h = document.createElement('div');
        h.className = 'home-group'; h.textContent = g;
        list.appendChild(h);
      }
      let hash = 0;
      for (const ch of s.id) hash = (hash * 31 + ch.charCodeAt(0)) >>> 0;
      const [bg, fg] = HOME_COLORS[hash % HOME_COLORS.length];
      const row = document.createElement('div');
      row.className = 'home-row';
      row.innerHTML = '<div class="home-ic" style="background:' + bg + ';color:' + fg + '">💬</div>' +
        '<div class="home-main"><div class="home-tt"></div><div class="home-sum"></div></div>' +
        '<div class="home-when">' + relTime(s.updatedAt) + '</div>' +
        '<button class="home-del" aria-label="删除">×</button>';
      row.querySelector('.home-tt').textContent = s.title;
      row.querySelector('.home-sum').textContent = sessionSummary(s);
      row.addEventListener('click', () => {
        currentId = s.id;
        $('homePage').classList.add('hidden');
        renderSession();
      });
      row.querySelector('.home-del').addEventListener('click', (e) => {
        e.stopPropagation();
        sessions = sessions.filter((x) => x.id !== s.id);
        if (currentId === s.id) currentId = null;
        saveSessions();
        renderHome();
      });
      list.appendChild(row);
    }
  }
  function showHome() {
    $('homeMenu').classList.add('hidden');
    renderHome();
    $('homePage').classList.remove('hidden');
  }
  $('homeSettingsBtn').addEventListener('click', openSettings);
  $('homeNewBtn').addEventListener('click', () => {
    currentId = null;
    $('homePage').classList.add('hidden');
    renderSession();
    $('missionTextarea').focus();
  });
  $('homeSearchBtn').addEventListener('click', () => {
    const w = $('homeSearchWrap');
    w.classList.toggle('hidden');
    if (!w.classList.contains('hidden')) $('homeSearch').focus();
    else { $('homeSearch').value = ''; renderHome(); }
  });
  $('homeSearch').addEventListener('input', renderHome);
  $('homeTermBtn').addEventListener('click', (e) => {
    e.stopPropagation();
    $('homeMenu').classList.toggle('hidden');
  });
  document.addEventListener('click', (e) => {
    if (!$('homeMenu').classList.contains('hidden') &&
        !$('homeMenu').contains(e.target)) $('homeMenu').classList.add('hidden');
  });
  async function showRootfsInfo() {
    toast('读取中…');
    try {
      const r = await Nexus.native.shell(
        "df -h / /var/nexus 2>/dev/null; echo ---; " +
        "du -sh /var/nexus 2>/dev/null; " +
        "find /var/nexus -type f 2>/dev/null | wc -l; " +
        "ls /var/nexus 2>/dev/null | head -20", 60);
      openSheet([{ label: 'Rootfs / 工作区', sub: String(r.stdout || '').trim().slice(0, 900) || '无输出', onTap: () => {} }]);
    } catch (e) { toast(e.message); }
  }
  $('homeMenu').addEventListener('click', async (e) => {
    const btn = e.target.closest('button[data-act]');
    if (!btn) return;
    $('homeMenu').classList.add('hidden');
    const act = btn.dataset.act;
    if (act === 'terminal') openTerminal();
    else if (act === 'rootfs') showRootfsInfo();
    else if (act === 'browser') {
      try { await Nexus.native.call('browser', 'show', {}); } catch (err) { toast(err.message); }
    } else if (act === 'sandbox') openSettings();
  });

  /* ===== Full-screen terminal (line mode over shell bridge) ===== */
  let termCwd = '/root';
  let termHist = [];
  let termHistIdx = -1;
  let termBusy = false;
  function termPrint(text) {
    const out = $('termPageOut');
    out.textContent += text;
    out.scrollTop = out.scrollHeight;
  }
  function termPromptText() {
    const p = termCwd === '/root' ? '~' : termCwd;
    return 'root@nexus:' + p + '#';
  }
  function openTerminal() {
    $('terminalPage').classList.remove('hidden');
    if (!$('termPageOut').textContent) {
      termPrint('NexusAI 终端（Alpine 沙盒）\n' +
        '整命令执行，非交互式：vim/top 等全屏程序不支持，请用非交互命令。\n\n');
    }
    $('termPrompt').textContent = termPromptText();
    setTimeout(() => $('termPageInput').focus(), 60);
  }
  function closeTerminal() {
    $('terminalPage').classList.add('hidden');
    $('termPageInput').blur();
  }
  $('termPageClose').addEventListener('click', closeTerminal);
  $('termPageClear').addEventListener('click', () => { $('termPageOut').textContent = ''; });
  async function runTermCommand(raw) {
    const cmd = raw.trim();
    termPrint(termPromptText() + ' ' + raw + '\n');
    if (!cmd) return;
    if (termHist[termHist.length - 1] !== cmd) termHist.push(cmd);
    termHistIdx = termHist.length;
    if (cmd === 'clear') { $('termPageOut').textContent = ''; return; }
    if (cmd === 'exit') { closeTerminal(); return; }
    if (termBusy) { termPrint('上一条命令还在运行…\n'); return; }
    termBusy = true;
    try {
      const wrapped = 'cd ' + JSON.stringify(termCwd) + ' 2>/dev/null; ' + cmd +
        '; echo "__NEXUS_CWD__$PWD"';
      const r = await Nexus.native.shell(wrapped, 180);
      let out = String(r.stdout || '');
      const m = out.match(/__NEXUS_CWD__(.*)\n?$/);
      if (m) { termCwd = m[1].trim() || termCwd; out = out.slice(0, m.index); }
      if (out) termPrint(out.endsWith('\n') ? out : out + '\n');
      const err = String(r.stderr || '');
      if (err) termPrint(err.endsWith('\n') ? err : err + '\n');
      if (r.exitCode) termPrint('[exit ' + r.exitCode + ']\n');
    } catch (e) {
      termPrint('错误：' + e.message + '\n');
    } finally {
      termBusy = false;
      $('termPrompt').textContent = termPromptText();
      const out = $('termPageOut');
      out.scrollTop = out.scrollHeight;
    }
  }
  $('termPageForm').addEventListener('submit', (e) => {
    e.preventDefault();
    const input = $('termPageInput');
    const raw = input.value;
    input.value = '';
    runTermCommand(raw);
  });
  $('termPageInput').addEventListener('keydown', (e) => {
    if (e.key === 'ArrowUp') { e.preventDefault(); termHistMove(-1); }
    else if (e.key === 'ArrowDown') { e.preventDefault(); termHistMove(1); }
  });
  function termHistMove(dir) {
    if (!termHist.length) return;
    termHistIdx = Math.min(termHist.length, Math.max(0, termHistIdx + dir));
    $('termPageInput').value = termHist[termHistIdx] || '';
  }
  $('termToolbar').addEventListener('click', async (e) => {
    const btn = e.target.closest('button[data-t]');
    if (!btn) return;
    const input = $('termPageInput');
    const t = btn.dataset.t;
    if (t === 'hide') input.blur();
    else if (t === 'esc') { input.value = ''; input.focus(); }
    else if (t === 'up') { termHistMove(-1); input.focus(); }
    else if (t === 'down') { termHistMove(1); input.focus(); }
    else if (t === 'tab') {
      const cur = input.value.trim();
      const hit = termHist.slice().reverse().find((h) => h.startsWith(cur) && h !== cur);
      if (hit) input.value = hit;
      input.focus();
    } else if (t === 'paste') {
      try { input.value += await navigator.clipboard.readText(); }
      catch (_) { toast('粘贴被拒绝，长按输入框粘贴'); }
      input.focus();
    } else if (t === 'copy') {
      try {
        await navigator.clipboard.writeText($('termPageOut').textContent);
        toast('已复制全部输出');
      } catch (_) { toast('复制失败'); }
    }
  });

  /* ===== Init ===== */
  loadSessions();
  if (sessions.length) currentId = sessions[0].id;
  paintModel();
  renderSession();
  syncComposer();
  showHome();
})(window);
