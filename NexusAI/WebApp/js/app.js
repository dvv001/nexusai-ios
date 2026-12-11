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
  $('drawerBtn').addEventListener('click', openDrawer);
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

  /* ===== Init ===== */
  loadSessions();
  if (sessions.length) currentId = sessions[0].id;
  paintModel();
  renderSession();
  syncComposer();
})(window);
