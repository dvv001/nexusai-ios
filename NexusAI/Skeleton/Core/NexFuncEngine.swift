// NexFuncEngine — local llama.cpp inference for NexFunc-1B.
//
// Pinned llama.cpp b13489 official xcframework (vendor/llama,
// staged in CI, checksum-verified). API shape follows that
// release's llama.h exactly. The model/context pointers live
// inside this actor so inference never runs on the main thread
// and the raw pointers are freed exactly once.

import Foundation
import llama

enum NexFuncEngineError: LocalizedError {
    case modelNotImported
    case modelLoadFailed(String)
    case contextFailed
    case tokenizeFailed
    case decodeFailed(Int32)

    var errorDescription: String? {
        switch self {
        case .modelNotImported:
            return "NexFunc-1B 模型还没有导入，请先在设置 → 模型供应商 → NexFunc-1B（本地）导入 GGUF 文件。"
        case .modelLoadFailed(let path):
            return "NexFunc-1B 模型载入失败：\(path)。请确认文件是完整的 GGUF。"
        case .contextFailed:
            return "NexFunc-1B 推理上下文创建失败（可能内存不足），请关掉其他 App 再试。"
        case .tokenizeFailed:
            return "NexFunc-1B 分词失败。"
        case .decodeFailed(let code):
            return "NexFunc-1B 推理失败（llama_decode=\(code)）。"
        }
    }
}

/// Where the imported GGUF lives inside the app container.
/// Import copies the file here (security-scoped URLs from the
/// Files picker cannot be held long-term).
enum NexFuncModelStore {
    static var modelsDirectory: URL {
        let docs = FileManager.default.urls(
            for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("Models",
                                              isDirectory: true)
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        return dir
    }

    static var modelURL: URL {
        modelsDirectory.appendingPathComponent("NexFunc-1B.gguf")
    }

    static var isImported: Bool {
        FileManager.default.fileExists(atPath: modelURL.path)
    }

    static var importedSizeBytes: Int64 {
        let attrs = try? FileManager.default.attributesOfItem(
            atPath: modelURL.path)
        return (attrs?[.size] as? NSNumber)?.int64Value ?? 0
    }

    /// Copy a picked GGUF into the container. Returns byte count.
    static func importModel(from picked: URL) throws -> Int64 {
        guard picked.pathExtension.lowercased() == "gguf" else {
            throw NexFuncEngineError.modelLoadFailed(
                "所选文件不是 .gguf：\(picked.lastPathComponent)")
        }
        let scoped = picked.startAccessingSecurityScopedResource()
        defer {
            if scoped { picked.stopAccessingSecurityScopedResource() }
        }
        let dest = modelURL
        let tmp = modelsDirectory.appendingPathComponent(
            "NexFunc-1B.gguf.tmp")
        try? FileManager.default.removeItem(at: tmp)
        try FileManager.default.copyItem(at: picked, to: tmp)
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: tmp, to: dest)
        return importedSizeBytes
    }

    static func removeModel() {
        try? FileManager.default.removeItem(at: modelURL)
    }
}

actor NexFuncEngine {
    static let shared = NexFuncEngine()

    private var model: OpaquePointer?
    private var context: OpaquePointer?
    private var backendReady = false

    var isLoaded: Bool { model != nil && context != nil }

    func loadIfNeeded() throws {
        if isLoaded { return }
        guard NexFuncModelStore.isImported else {
            throw NexFuncEngineError.modelNotImported
        }
        if !backendReady {
            llama_backend_init()
            backendReady = true
        }
        var mparams = llama_model_default_params()
        mparams.n_gpu_layers = -1  // all layers on Metal
        let path = NexFuncModelStore.modelURL.path
        guard let loaded = llama_model_load_from_file(path, mparams)
        else {
            throw NexFuncEngineError.modelLoadFailed(path)
        }
        var cparams = llama_context_default_params()
        // 4096 keeps KV memory small on a 4GB iPhone 12.
        // n_batch caps ONE llama_decode call: build 41 fed a
        // >512-token prompt in a single batch and every turn
        // failed llama_decode=-1. generate() now prefills in
        // <=n_batch chunks and guards total tokens vs n_ctx.
        cparams.n_ctx = 4096
        cparams.n_batch = 512
        cparams.n_ubatch = 512
        cparams.n_threads = 4
        cparams.n_threads_batch = 4
        guard let ctx = llama_init_from_model(loaded, cparams) else {
            llama_model_free(loaded)
            throw NexFuncEngineError.contextFailed
        }
        model = loaded
        context = ctx
    }

    func unload() {
        if let context { llama_free(context) }
        if let model { llama_model_free(model) }
        context = nil
        model = nil
    }

    /// One greedy generation. `userText` is wrapped with the
    /// model's own chat template (Gemma) when present.
    func generate(userText: String, maxTokens: Int = 256,
                  jsonGrammar: Bool = false) throws
        -> String {
        try loadIfNeeded()
        guard let model, let context else {
            throw NexFuncEngineError.contextFailed
        }
        let prompt = applyChatTemplate(model: model,
                                       userText: userText)
        guard let vocab = llama_model_get_vocab(model) else {
            throw NexFuncEngineError.tokenizeFailed
        }

        // Fresh KV for every call: each NexFunc turn is
        // self-contained (function list + task in the prompt).
        llama_memory_clear(llama_get_memory(context), true)

        var tokens = try tokenize(vocab: vocab, text: prompt)
        guard !tokens.isEmpty else {
            throw NexFuncEngineError.tokenizeFailed
        }
        // Token guard: prompt + generation must fit n_ctx.
        // Over-long prompts keep the head (function list) and
        // the tail (the task), dropping the middle.
        let cappedMaxTokens = min(max(maxTokens, 128), 256)
        let maxPromptTokens = 4096 - cappedMaxTokens - 16
        if tokens.count > maxPromptTokens {
            let tailCount = min(512, maxPromptTokens / 2)
            tokens = Array(tokens.prefix(maxPromptTokens - tailCount))
                + Array(tokens.suffix(tailCount))
        }

        let sampler = llama_sampler_chain_init(
            llama_sampler_chain_default_params())
        // Temperature 0 (greedy) + repeat penalty 1.1.
        llama_sampler_chain_add(
            sampler,
            llama_sampler_init_penalties(
                llama_vocab_n_tokens(vocab), 64, 1.1, 0, 0))
        if jsonGrammar {
            // Lock tool selection to one JSON object.
            let grammar = "root ::= call\n"
                + "call ::= \"{\" ws \"\\\"function\\\"\" ws \":\" ws string ws \",\" ws \"\\\"arguments\\\"\" ws \":\" ws value ws \"}\"\n"
                + "object ::= \"{\" ws (member (ws \",\" ws member)*)? ws \"}\"\n"
                + "member ::= string ws \":\" ws value\n"
                + "value ::= object | array | string | number | \"true\" | \"false\" | \"null\"\n"
                + "array ::= \"[\" ws (value (ws \",\" ws value)*)? ws \"]\"\n"
                + "string ::= \"\\\"\" ([^\"\\\\] | \"\\\\\" [.])* \"\\\"\"\n"
                + "number ::= \"-\"? [0-9]+ (\".\" [0-9]+)?\n"
                + "ws ::= [ \\t\\n]*\n"
            llama_sampler_chain_add(
                sampler,
                llama_sampler_init_grammar(vocab, grammar, "root"))
        }
        llama_sampler_chain_add(sampler, llama_sampler_init_greedy())
        defer { llama_sampler_free(sampler) }

        // llama_batch_get_one stores the token pointer, so the
        // buffer must outlive every decode: one stable allocation
        // reused for the prompt and each generated token.
        let capacity = max(tokens.count, 1)
        let buffer = UnsafeMutablePointer<llama_token>.allocate(
            capacity: capacity)
        defer { buffer.deallocate() }
        for (index, token) in tokens.enumerated() {
            buffer[index] = token
        }
        // Chunked prefill: never hand llama_decode more than
        // n_batch (512) tokens at once (build 41 bug).
        var offset = 0
        while offset < tokens.count {
            let chunk = min(512, tokens.count - offset)
            let batch = llama_batch_get_one(
                buffer + offset, Int32(chunk))
            let rc = llama_decode(context, batch)
            guard rc == 0 else {
                throw NexFuncEngineError.decodeFailed(rc)
            }
            offset += chunk
        }
        var output = ""
        var generated = 0
        while generated < cappedMaxTokens {
            let next = llama_sampler_sample(sampler, context, -1)
            if llama_vocab_is_eog(vocab, next) { break }
            output += piece(vocab: vocab, token: next)
            generated += 1
            buffer[0] = next
            let batch = llama_batch_get_one(buffer, 1)
            let rc = llama_decode(context, batch)
            guard rc == 0 else {
                throw NexFuncEngineError.decodeFailed(rc)
            }
        }
        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func applyChatTemplate(model: OpaquePointer,
                                   userText: String) -> String {
        guard let tmpl = llama_model_chat_template(model, nil) else {
            return userText
        }
        let role = strdup("user")
        let content = strdup(userText)
        defer { free(role); free(content) }
        var message = llama_chat_message(role: role, content: content)
        let capacity = Int32(userText.utf8.count * 2 + 256)
        var buffer = [CChar](repeating: 0, count: Int(capacity))
        let written = withUnsafePointer(to: &message) { ptr in
            llama_chat_apply_template(
                tmpl, ptr, 1, true, &buffer, capacity)
        }
        guard written > 0, written <= capacity else { return userText }
        return String(cString: buffer)
    }

    private func tokenize(vocab: OpaquePointer, text: String) throws
        -> [llama_token] {
        let count = llama_tokenize(
            vocab, text, Int32(text.utf8.count), nil, 0, true, true)
        guard count < 0 else {
            if count == 0 { return [] }
            throw NexFuncEngineError.tokenizeFailed
        }
        var tokens = [llama_token](
            repeating: 0, count: Int(-count))
        let filled = llama_tokenize(
            vocab, text, Int32(text.utf8.count),
            &tokens, Int32(tokens.count), true, true)
        guard filled >= 0 else {
            throw NexFuncEngineError.tokenizeFailed
        }
        return Array(tokens.prefix(Int(filled)))
    }

    private func piece(vocab: OpaquePointer, token: llama_token)
        -> String {
        var buffer = [CChar](repeating: 0, count: 64)
        let written = llama_token_to_piece(
            vocab, token, &buffer, Int32(buffer.count), 0, false)
        guard written > 0 else { return "" }
        let bytes = buffer.prefix(Int(written)).map {
            UInt8(bitPattern: $0)
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}
