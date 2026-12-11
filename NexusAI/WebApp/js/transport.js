/* NexusAI single-agent transport: chat completions with native tool calling.
   OpenAI-compatible endpoints (DeepSeek etc.) use tools/tool_calls;
   Anthropic native endpoints use tool_use/tool_result blocks. Internal
   message shape is OpenAI-style: {role, content, tool_calls?, tool_call_id?}. */
(function (global) {
  'use strict';
  const Nexus = (global.Nexus = global.Nexus || {});
  const { state } = Nexus;

  function isAnthropic(url) {
    return String(url || '').toLowerCase().includes('/v1/messages');
  }
  function isReasoning(model) {
    const m = String(model || '').toLowerCase();
    return m.includes('deepseek-reasoner') || m.includes('deepseek-r1') ||
      /(^|\/)o[134](-|$)/.test(m);
  }

  function toAnthropicMessages(messages) {
    const out = [];
    for (const msg of messages) {
      if (msg.role === 'system') continue;
      if (msg.role === 'tool') {
        // Anthropic wants all tool_result blocks for one assistant turn
        // merged into a single user message.
        const block = {
          type: 'tool_result', tool_use_id: msg.tool_call_id,
          content: String(msg.content || '')
        };
        const last = out[out.length - 1];
        if (last && last.role === 'user' && Array.isArray(last.content) &&
            last.content.length && last.content[0].type === 'tool_result') {
          last.content.push(block);
        } else {
          out.push({ role: 'user', content: [block] });
        }
      } else if (msg.role === 'assistant' && msg.tool_calls && msg.tool_calls.length) {
        const blocks = [];
        if (msg.content) blocks.push({ type: 'text', text: msg.content });
        for (const tc of msg.tool_calls) {
          let input = {};
          try { input = JSON.parse(tc.function.arguments || '{}'); } catch (_) {}
          blocks.push({ type: 'tool_use', id: tc.id, name: tc.function.name, input });
        }
        out.push({ role: 'assistant', content: blocks });
      } else if (msg.role === 'user' && Array.isArray(msg.images) && msg.images.length) {
        // Vision turn: text block + base64 image blocks.
        const blocks = [{ type: 'text', text: String(msg.content || '') || '（空）' }];
        for (const img of msg.images) {
          const m = /^data:([^;]+);base64,(.*)$/.exec(img.dataUrl || '');
          if (m) {
            blocks.push({
              type: 'image',
              source: { type: 'base64', media_type: m[1], data: m[2] }
            });
          }
        }
        const last = out[out.length - 1];
        if (last && last.role === 'user' && typeof last.content === 'string') {
          // Anthropic requires alternating roles: fold the prior user
          // text into this message instead of two user turns in a row.
          blocks[0].text = last.content + '\n\n' + blocks[0].text;
          out[out.length - 1] = { role: 'user', content: blocks };
        } else if (last && last.role === 'user' && Array.isArray(last.content) &&
                   last.content.length && last.content[0].type === 'tool_result') {
          last.content.push.apply(last.content, blocks);
        } else {
          out.push({ role: 'user', content: blocks });
        }
      } else {
        const text = String(msg.content || '') || '（空）';
        const last = out[out.length - 1];
        if (last && last.role === msg.role && typeof last.content === 'string') {
          last.content += '\n\n' + text; // Anthropic requires alternating roles
        } else {
          out.push({ role: msg.role, content: text });
        }
      }
    }
    // Anthropic also requires the first message to be from the user.
    if (out.length && out[0].role !== 'user') {
      out.unshift({ role: 'user', content: '（继续）' });
    }
    return out;
  }

  async function requestChat({ messages, tools, onText, signal }) {
    const endpoint = String(state.api.baseUrl || '').trim();
    const key = String(state.api.apiKey || '').trim();
    const model = String(state.api.model || '').trim();
    if (!key) throw new Error('未填写 API Key，请先在设置里配置');
    if (!endpoint) throw new Error('未填写接口地址');

    const anthropic = isAnthropic(endpoint);
    const useStream = Boolean(state.api.stream && onText);
    const headers = { 'Content-Type': 'application/json' };
    let body;
    if (anthropic) {
      headers['x-api-key'] = key;
      headers['anthropic-version'] = '2023-06-01';
      headers['anthropic-dangerous-direct-browser-access'] = 'true';
      const sys = messages.filter((m) => m.role === 'system').map((m) => m.content).join('\n\n');
      body = {
        model, max_tokens: 8192, stream: useStream,
        system: sys,
        messages: toAnthropicMessages(messages),
        tools: (tools || []).map((t) => ({
          name: t.function.name,
          description: t.function.description,
          input_schema: t.function.parameters
        }))
      };
    } else {
      headers['Authorization'] = 'Bearer ' + key;
      // Vision turns carry transient msg.images; convert to OpenAI
      // content parts and never leak the internal field to the API.
      const wire = messages.map((m) => {
        if (m.role === 'user' && Array.isArray(m.images) && m.images.length) {
          return {
            role: 'user',
            content: [{ type: 'text', text: String(m.content || '') }].concat(
              m.images.map((img) => ({
                type: 'image_url', image_url: { url: img.dataUrl }
              })))
          };
        }
        if (m.images) {
          const clean = Object.assign({}, m);
          delete clean.images;
          return clean;
        }
        return m;
      });
      body = { model, stream: useStream, messages: wire };
      if (tools && tools.length) body.tools = tools;
      if (!isReasoning(model)) {
        const t = Number(state.api.temperature);
        body.temperature = Number.isFinite(t) ? Math.min(2, Math.max(0, t)) : 0.3;
      }
      // Some OpenAI-compatible gateways reject unknown fields with 400;
      // only ask for streamed usage where it is known to be accepted.
      if (useStream && /api\.openai\.com|api\.deepseek\.com/.test(endpoint)) {
        body.stream_options = { include_usage: true };
      }
    }

    // Hard timeout so a hung connection does not spin forever; the
    // user's stop button (outer signal) still aborts immediately.
    const ctrl = new AbortController();
    let timedOut = false;
    const timer = setTimeout(() => { timedOut = true; ctrl.abort(); }, 300000);
    const onOuterAbort = () => ctrl.abort();
    if (signal) {
      if (signal.aborted) ctrl.abort();
      else signal.addEventListener('abort', onOuterAbort, { once: true });
    }
    let response;
    try {
      response = await fetch(endpoint, {
        method: 'POST', headers, body: JSON.stringify(body), signal: ctrl.signal
      });
    } catch (e) {
      clearTimeout(timer);
      if (signal) signal.removeEventListener('abort', onOuterAbort);
      if (timedOut) throw new Error('请求超时（5 分钟无响应），已中断');
      if (e && e.name === 'AbortError') throw e;
      throw new Error('网络请求失败：' + ((e && e.message) || e) +
        '（检查网络，或接口地址是否可达）');
    }
    try {
      if (!response.ok) {
        let msg = 'HTTP ' + response.status;
        try {
          const text = await response.text();
          try {
            const d = JSON.parse(text);
            msg = (d && d.error && d.error.message) || text || msg;
          } catch (_) { msg = text || msg; }
        } catch (_) {}
        throw new Error(msg);
      }
      if (useStream && response.body && response.body.getReader) {
        return await readStream(response, anthropic, onText);
      }
      const data = await response.json();
      return parseWhole(data, anthropic);
    } catch (e) {
      if (timedOut) throw new Error('请求超时（5 分钟），已中断');
      throw e;
    } finally {
      clearTimeout(timer);
      if (signal) signal.removeEventListener('abort', onOuterAbort);
    }
  }

  function parseWhole(data, anthropic) {
    let content = '';
    const toolCalls = [];
    let usage = 0;
    if (anthropic) {
      for (const blk of data.content || []) {
        if (blk.type === 'text') content += blk.text || '';
        else if (blk.type === 'tool_use') {
          toolCalls.push({
            id: blk.id, type: 'function',
            function: { name: blk.name, arguments: JSON.stringify(blk.input || {}) }
          });
        }
      }
      usage = ((data.usage || {}).input_tokens || 0) + ((data.usage || {}).output_tokens || 0);
      return { content, toolCalls, usageTokens: usage, finishReason: data.stop_reason || '' };
    }
    const msg = (data.choices && data.choices[0] && data.choices[0].message) || {};
    content = msg.content || '';
    for (const tc of msg.tool_calls || []) {
      if (!tc || !tc.function || !tc.function.name) continue;
      toolCalls.push({
        id: tc.id || Nexus.util.uid('call'), type: 'function',
        function: { name: tc.function.name, arguments: tc.function.arguments || '{}' }
      });
    }
    usage = (data.usage && data.usage.total_tokens) || 0;
    return {
      content, toolCalls, usageTokens: usage,
      finishReason: (data.choices && data.choices[0] && data.choices[0].finish_reason) || ''
    };
  }

  async function readStream(response, anthropic, onText) {
    const reader = response.body.getReader();
    const decoder = new TextDecoder('utf-8');
    let buffer = '';
    let content = '';
    let usage = 0;
    let finishReason = '';
    let streamError = '';
    const callsByIndex = new Map(); // index -> {id,name,args}
    const anthropicBlocks = new Map(); // block index -> {id,name,json}

    const handle = (raw) => {
      const line = raw.trim();
      if (!line.startsWith('data:')) return;
      const payload = line.slice(5).trim();
      if (!payload || payload === '[DONE]') return;
      let p;
      try { p = JSON.parse(payload); } catch (_) { return; }
      if (p.error && p.error.message) { streamError = p.error.message; return; }

      if (anthropic) {
        if (p.type === 'message_start' && p.message && p.message.usage) {
          usage += p.message.usage.input_tokens || 0;
        } else if (p.type === 'content_block_start' && p.content_block && p.content_block.type === 'tool_use') {
          anthropicBlocks.set(p.index, { id: p.content_block.id, name: p.content_block.name, json: '' });
        } else if (p.type === 'content_block_delta' && p.delta) {
          if (p.delta.type === 'text_delta' && p.delta.text) {
            content += p.delta.text;
            if (onText) onText(content);
          } else if (p.delta.type === 'input_json_delta') {
            const b = anthropicBlocks.get(p.index);
            if (b) b.json += p.delta.partial_json || '';
          }
        } else if (p.type === 'message_delta') {
          if (p.delta && p.delta.stop_reason) finishReason = p.delta.stop_reason;
          if (p.usage) usage += p.usage.output_tokens || 0;
        }
        return;
      }

      if (p.usage && p.usage.total_tokens) usage = p.usage.total_tokens;
      const choice = p.choices && p.choices[0];
      if (!choice) return;
      if (choice.finish_reason) finishReason = choice.finish_reason;
      const delta = choice.delta || {};
      if (delta.content) {
        content += delta.content;
        if (onText) onText(content);
      }
      for (const tc of delta.tool_calls || []) {
        const idx = tc.index != null ? tc.index : callsByIndex.size;
        let cur = callsByIndex.get(idx);
        if (!cur) { cur = { id: '', name: '', args: '' }; callsByIndex.set(idx, cur); }
        if (tc.id) cur.id = tc.id;
        if (tc.function && tc.function.name) cur.name += tc.function.name;
        if (tc.function && tc.function.arguments) cur.args += tc.function.arguments;
      }
    };

    while (true) {
      const { done, value } = await reader.read();
      if (done) {
        buffer += decoder.decode();
        if (buffer.trim()) buffer.split('\n').forEach(handle);
        break;
      }
      buffer += decoder.decode(value, { stream: true });
      const lines = buffer.split('\n');
      buffer = lines.pop() || '';
      for (const l of lines) handle(l);
    }
    if (streamError) {
      if (!content && !callsByIndex.size && !anthropicBlocks.size) {
        throw new Error(streamError);
      }
      // Partial result arrived before the error: keep it, but say so
      // instead of silently presenting a truncated answer as complete.
      content += '\n\n[流式输出中断：' + streamError + ']';
    }
    const toolCalls = [];
    if (anthropic) {
      for (const b of anthropicBlocks.values()) {
        toolCalls.push({
          id: b.id || Nexus.util.uid('call'), type: 'function',
          function: { name: b.name, arguments: b.json || '{}' }
        });
      }
    } else {
      for (const c of callsByIndex.values()) {
        if (!c.name) continue;
        toolCalls.push({
          id: c.id || Nexus.util.uid('call'), type: 'function',
          function: { name: c.name, arguments: c.args || '{}' }
        });
      }
    }
    return { content, toolCalls, usageTokens: usage, finishReason };
  }

  Nexus.transport = { requestChat, isAnthropic };
})(window);
