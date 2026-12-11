/* NexusAI single-agent: config + utils only.
   API config keeps the legacy key 'nexusai_ios_real_cfg' so the user's
   saved key/base/model carry over. Old squad/skill/MCP keys are ignored. */
(function (global) {
  'use strict';
  const Nexus = (global.Nexus = global.Nexus || {});

  const API_KEY = 'nexusai_ios_real_cfg';
  const SESSIONS_KEY = 'nexusai_sessions_v1';
  const MEMORY_KEY = 'nexusai_agent_memory';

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
    setJson(key, val) {
      try { global.localStorage.setItem(key, JSON.stringify(val)); } catch (_) {}
    }
  };

  function loadApi() {
    const saved = ls.getJson(API_KEY, null);
    if (saved && typeof saved === 'object') {
      if (saved.baseUrl) state.api.baseUrl = saved.baseUrl;
      if (typeof saved.apiKey === 'string') state.api.apiKey = saved.apiKey;
      if (saved.model) state.api.model = saved.model;
      if (typeof saved.temperature === 'number' && Number.isFinite(saved.temperature)) {
        state.api.temperature = saved.temperature;
      }
      if (typeof saved.stream === 'boolean') state.api.stream = saved.stream;
    }
  }
  function saveApi() { ls.setJson(API_KEY, state.api); }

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
    }
  };

  loadApi();
  Nexus.state = state;
  Nexus.util = util;
  Nexus.store = { ls, PRESETS, contextWindow, saveApi, SESSIONS_KEY, MEMORY_KEY };
})(window);
