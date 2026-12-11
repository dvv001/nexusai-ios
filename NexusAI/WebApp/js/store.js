/* NexusAI single-agent: config + utils.
   API config keeps the legacy key 'nexusai_ios_real_cfg' so the user's
   saved key/base/model carry over; build 21 adds a provider list
   ('nexusai_providers_v1') mirrored into state.api + the legacy key.
   Also: token usage stats, env vars, soul text, app log, appearance. */
(function (global) {
  'use strict';
  const Nexus = (global.Nexus = global.Nexus || {});

  const API_KEY = 'nexusai_ios_real_cfg';
  const PROVIDERS_KEY = 'nexusai_providers_v1';
  const SESSIONS_KEY = 'nexusai_sessions_v1';
  const MEMORY_KEY = 'nexusai_agent_memory';
  const USAGE_KEY = 'nexusai_usage_v1';
  const ENV_KEY = 'nexusai_env_v1';
  const SOUL_KEY = 'nexusai_soul_v1';
  const LOG_KEY = 'nexusai_log_v1';
  const APPEARANCE_KEY = 'nexusai_appearance_v1';
  const SKILLS_CACHE_KEY = 'nexusai_skills_cache_v1';

  const PRESETS = {
    deepseek: { name: 'DeepSeek 官方', baseUrl: 'https://api.deepseek.com/v1/chat/completions', model: 'deepseek-chat' },
    claude: { name: 'Anthropic Claude', baseUrl: 'https://api.anthropic.com/v1/messages', model: 'claude-3-7-sonnet-latest' },
    siliconflow: { name: '硅基流动 SiliconFlow', baseUrl: 'https://api.siliconflow.cn/v1/chat/completions', model: 'deepseek-ai/DeepSeek-V3' },
    qwen: { name: '阿里百炼 (通义千问)', baseUrl: 'https://dashscope.aliyuncs.com/compatible-mode/v1/chat/completions', model: 'qwen-plus' },
    openai: { name: 'OpenAI 官方', baseUrl: 'https://api.openai.com/v1/chat/completions', model: 'gpt-4o-mini' },
    kimi: { name: '月之暗面 Kimi', baseUrl: 'https://api.moonshot.cn/v1/chat/completions', model: 'moonshot-v1-32k' },
    gemini: { name: 'Google Gemini', baseUrl: 'https://generativelanguage.googleapis.com/v1beta/openai/chat/completions', model: 'gemini-2.5-flash' }
  };

  // Rough context windows for the usage line (estimate only).
  function contextWindow(model) {
    const m = String(model || '').toLowerCase();
    if (m.includes('gemini')) return 1048576;
    if (m.includes('claude')) return 200000;
    if (m.includes('deepseek')) return 128000;
    if (m.includes('qwen')) return 131072;
    if (m.includes('kimi') || m.includes('moonshot')) return 131072;
    if (m.includes('gpt-4o')) return 128000;
    if (m.includes('gpt-5')) return 400000;
    return 128000;
  }

  const state = {
    api: {
      baseUrl: PRESETS.deepseek.baseUrl,
      apiKey: '',
      model: PRESETS.deepseek.model,
      temperature: 0.3,
      stream: true
    },
    isExecuting: false,
    abortCtrl: null
  };

  const ls = {
    getJson(key, fallback) {
      try {
        const raw = global.localStorage.getItem(key);
        return raw ? JSON.parse(raw) : fallback;
      } catch (_) { return fallback; }
    },
    // Returns true on success; quota errors are reported, not swallowed.
    setJson(key, val) {
      try {
        global.localStorage.setItem(key, JSON.stringify(val));
        return true;
      } catch (_) { return false; }
    },
    getText(key, fallback) {
      try {
        const raw = global.localStorage.getItem(key);
        return raw == null ? (fallback || '') : raw;
      } catch (_) { return fallback || ''; }
    },
    setText(key, val) {
      try { global.localStorage.setItem(key, String(val)); return true; }
      catch (_) { return false; }
    },
    remove(key) { try { global.localStorage.removeItem(key); } catch (_) {} }
  };

  const util = {
    escHtml(str) {
      return String(str == null ? '' : str)
        .replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
        .replace(/"/g, '&quot;').replace(/'/g, '&#39;');
    },
    uid(prefix) {
      return prefix + '-' + Date.now().toString(36) + Math.random().toString(36).slice(2, 7);
    },
    fmtTokens(n) {
      n = Math.max(0, Math.round(n || 0));
      if (n >= 1000) return (n / 1000).toFixed(1).replace(/\.0$/, '') + 'k';
      return String(n);
    },
    estimateTokens(text) {
      // CJK ~1.5 chars/token, ASCII ~4; blended rough estimate.
      const s = String(text || '');
      let cjk = 0;
      for (const ch of s) if (ch >= '\u2e80') cjk++;
      return Math.ceil(cjk / 1.5 + (s.length - cjk) / 4);
    },
    shellQuote(s) {
      return "'" + String(s).replace(/'/g, "'\\''") + "'";
    }
  };

  /* ===== Providers (multi-config list, one active) ===== */
  let providers = { list: [], activeId: null };

  function normalizeProvider(p) {
    if (!p || typeof p !== 'object') return null;
    return {
      id: p.id || util.uid('prov'),
      name: String(p.name || '未命名服务商'),
      baseUrl: String(p.baseUrl || ''),
      apiKey: String(p.apiKey || ''),
      model: String(p.model || ''),
      temperature: (typeof p.temperature === 'number' && Number.isFinite(p.temperature))
        ? p.temperature : 0.3,
      stream: p.stream !== false
    };
  }
  function applyActiveToState() {
    const active = providers.list.find((p) => p.id === providers.activeId) || providers.list[0];
    if (!active) return;
    providers.activeId = active.id;
    state.api.baseUrl = active.baseUrl;
    state.api.apiKey = active.apiKey;
    state.api.model = active.model;
    state.api.temperature = active.temperature;
    state.api.stream = active.stream;
  }
  function persistProviders() {
    ls.setJson(PROVIDERS_KEY, providers);
    ls.setJson(API_KEY, state.api); // legacy mirror for old builds
  }
  function loadProviders() {
    const saved = ls.getJson(PROVIDERS_KEY, null);
    if (saved && Array.isArray(saved.list) && saved.list.length) {
      providers = {
        list: saved.list.map(normalizeProvider).filter(Boolean),
        activeId: saved.activeId || null
      };
    }
    if (!providers.list.length) {
      // Migrate the legacy single config into the first provider.
      const legacy = ls.getJson(API_KEY, null) || {};
      const match = Object.values(PRESETS).find((v) => v.baseUrl === legacy.baseUrl);
      providers = {
        list: [normalizeProvider({
          name: match ? match.name : '默认服务商',
          baseUrl: legacy.baseUrl || PRESETS.deepseek.baseUrl,
          apiKey: legacy.apiKey || '',
          model: legacy.model || PRESETS.deepseek.model,
          temperature: legacy.temperature,
          stream: legacy.stream
        })],
        activeId: null
      };
      providers.activeId = providers.list[0].id;
    }
    applyActiveToState();
  }
  function saveApi() {
    // Write state.api back into the active provider entry.
    const active = providers.list.find((p) => p.id === providers.activeId);
    if (active) {
      active.baseUrl = state.api.baseUrl;
      active.apiKey = state.api.apiKey;
      active.model = state.api.model;
      active.temperature = state.api.temperature;
      active.stream = state.api.stream;
    }
    persistProviders();
  }
  const providerApi = {
    list() { return providers.list.slice(); },
    activeId() { return providers.activeId; },
    get(id) { return providers.list.find((p) => p.id === id) || null; },
    add(p) {
      const entry = normalizeProvider(p);
      providers.list.push(entry);
      persistProviders();
      return entry;
    },
    update(id, patch) {
      const entry = providerApi.get(id);
      if (!entry) return null;
      Object.assign(entry, normalizeProvider(Object.assign({}, entry, patch, { id })));
      if (id === providers.activeId) applyActiveToState();
      persistProviders();
      return entry;
    },
    remove(id) {
      if (providers.list.length <= 1) return false;
      providers.list = providers.list.filter((p) => p.id !== id);
      if (providers.activeId === id) providers.activeId = providers.list[0].id;
      applyActiveToState();
      persistProviders();
      return true;
    },
    activate(id) {
      if (!providerApi.get(id)) return false;
      providers.activeId = id;
      applyActiveToState();
      persistProviders();
      return true;
    },
    // Backup restore: swap the whole list in memory (no restart needed).
    replace(list, activeId) {
      const clean = (Array.isArray(list) ? list : [])
        .map(normalizeProvider).filter(Boolean);
      if (!clean.length) return false;
      providers = { list: clean, activeId: activeId || null };
      applyActiveToState();
      persistProviders();
      return true;
    }
  };

  /* ===== Token usage stats ===== */
  function todayKey(d) {
    d = d || new Date();
    return d.getFullYear() + '-' + String(d.getMonth() + 1).padStart(2, '0') +
      '-' + String(d.getDate()).padStart(2, '0');
  }
  function loadUsage() {
    const u = ls.getJson(USAGE_KEY, null);
    if (u && typeof u === 'object') {
      return {
        total: u.total || 0,
        byModel: (u.byModel && typeof u.byModel === 'object') ? u.byModel : {},
        byDay: (u.byDay && typeof u.byDay === 'object') ? u.byDay : {}
      };
    }
    return { total: 0, byModel: {}, byDay: {} };
  }
  function recordUsage(model, tokens) {
    const n = Math.round(tokens || 0);
    if (!n || n < 0) return;
    const u = loadUsage();
    u.total += n;
    const m = String(model || '未知模型');
    u.byModel[m] = (u.byModel[m] || 0) + n;
    const day = todayKey();
    u.byDay[day] = (u.byDay[day] || 0) + n;
    const days = Object.keys(u.byDay).sort();
    while (days.length > 90) delete u.byDay[days.shift()];
    ls.setJson(USAGE_KEY, u);
  }
  function usageSummary() {
    const u = loadUsage();
    return { total: u.total, today: u.byDay[todayKey()] || 0, byModel: u.byModel, byDay: u.byDay };
  }
  function clearUsage() { ls.remove(USAGE_KEY); }
  function replaceUsage(u) {
    if (!u || typeof u !== 'object') return;
    const num = (v) => (typeof v === 'number' && Number.isFinite(v) && v > 0) ? Math.round(v) : 0;
    const map = (o) => {
      const out = {};
      if (o && typeof o === 'object') {
        for (const [k, v] of Object.entries(o)) if (num(v)) out[String(k)] = num(v);
      }
      return out;
    };
    ls.setJson(USAGE_KEY, { total: num(u.total), byModel: map(u.byModel), byDay: map(u.byDay) });
  }

  /* ===== Env vars (injected into shell executions) ===== */
  const ENV_NAME_RE = /^[A-Za-z_][A-Za-z0-9_]*$/;
  function loadEnv() {
    const e = ls.getJson(ENV_KEY, {});
    const out = {};
    if (e && typeof e === 'object') {
      for (const [k, v] of Object.entries(e)) {
        if (ENV_NAME_RE.test(k)) out[k] = String(v);
      }
    }
    return out;
  }
  function saveEnv(map) {
    const out = {};
    for (const [k, v] of Object.entries(map || {})) {
      if (ENV_NAME_RE.test(k)) out[k] = String(v);
    }
    return ls.setJson(ENV_KEY, out);
  }
  // "export K='v' K2='v2'; " prefix, or '' when no vars set.
  function envPrefix() {
    const env = loadEnv();
    const keys = Object.keys(env);
    if (!keys.length) return '';
    return 'export ' + keys.map((k) => k + '=' + util.shellQuote(env[k])).join(' ') + '; ';
  }

  /* ===== Soul (custom system-prompt append) + skills cache ===== */
  function loadSoul() { return ls.getText(SOUL_KEY, ''); }
  function saveSoul(text) { return ls.setText(SOUL_KEY, String(text || '').slice(0, 4000)); }
  function loadSkillsCache() {
    const arr = ls.getJson(SKILLS_CACHE_KEY, []);
    return Array.isArray(arr) ? arr.filter((x) => typeof x === 'string') : [];
  }
  function saveSkillsCache(names) { ls.setJson(SKILLS_CACHE_KEY, (names || []).slice(0, 100)); }

  /* ===== App log (ring buffer, newest last) ===== */
  const LOG_CAP = 200;
  function loadLog() {
    const arr = ls.getJson(LOG_KEY, []);
    return Array.isArray(arr) ? arr : [];
  }
  function logEvent(type, text) {
    const arr = loadLog();
    arr.push({ t: Date.now(), type: String(type || 'info'), text: String(text || '').slice(0, 500) });
    ls.setJson(LOG_KEY, arr.slice(-LOG_CAP));
  }
  function clearLog() { ls.remove(LOG_KEY); }

  /* ===== Appearance ===== */
  function loadAppearance() {
    const v = ls.getText(APPEARANCE_KEY, 'system');
    return ['light', 'dark', 'system'].includes(v) ? v : 'system';
  }
  function saveAppearance(v) { ls.setText(APPEARANCE_KEY, v); }
  function applyAppearance() {
    const pref = loadAppearance();
    const dark = pref === 'dark' ||
      (pref === 'system' && global.matchMedia &&
        global.matchMedia('(prefers-color-scheme: dark)').matches);
    if (global.document && global.document.documentElement) {
      global.document.documentElement.dataset.theme = dark ? 'dark' : 'light';
    }
    return dark;
  }

  loadProviders();
  Nexus.state = state;
  Nexus.util = util;
  Nexus.store = {
    ls, PRESETS, contextWindow, saveApi, SESSIONS_KEY, MEMORY_KEY,
    providers: providerApi,
    recordUsage, usageSummary, clearUsage, replaceUsage,
    loadEnv, saveEnv, envPrefix, ENV_NAME_RE,
    loadSoul, saveSoul, loadSkillsCache, saveSkillsCache,
    loadLog, logEvent, clearLog,
    loadAppearance, saveAppearance, applyAppearance
  };
})(window);
