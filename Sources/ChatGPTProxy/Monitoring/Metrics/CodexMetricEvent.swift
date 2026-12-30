import Foundation

// 仅解码监控所需字段；阶段推进与用量去重由会话、统计层分别负责。
struct CodexMetricEvent: Decodable {
    var type: String
    var timestamp: String
    var ordinal: Int?
    var payload: Payload

    struct Usage: Decodable {
        var input_tokens: Int?
        var output_tokens: Int?
        var cached_input_tokens: Int?
        var cache_write_input_tokens: Int?

        var nonnegative: Bool {
            (input_tokens ?? 0) >= 0 && (output_tokens ?? 0) >= 0 &&
            (cached_input_tokens ?? 0) >= 0 && (cache_write_input_tokens ?? 0) >= 0
        }

        // 只约束单次响应；长会话的累计计数器用完整的 64 位，先求差再校验。
        var validResponse: Bool {
            let input = input_tokens ?? 0, output = output_tokens ?? 0
            return nonnegative && UInt32(exactly: input) != nil && UInt32(exactly: output) != nil
        }

        func difference(from previous: Usage) -> Usage {
            func delta(_ key: KeyPath<Usage, Int?>) -> Int {
                max(0, (self[keyPath: key] ?? 0) - (previous[keyPath: key] ?? 0))
            }
            return Usage(input_tokens: delta(\.input_tokens), output_tokens: delta(\.output_tokens),
                         cached_input_tokens: cached_input_tokens != nil && previous.cached_input_tokens != nil ? delta(\.cached_input_tokens) : nil,
                         cache_write_input_tokens: delta(\.cache_write_input_tokens))
        }
    }

    struct Info: Decodable {
        var total_token_usage: Usage?
        var last_token_usage: Usage?
    }

    struct Window: Decodable {
        var used_percent: Double?
        var window_minutes: Double?
        var resets_at: Double?
        var resets_in_seconds: Double?
    }

    struct Limits: Decodable {
        var limit_id: String?
        var plan_type: String?
        var primary: Window?
        var secondary: Window?
    }

    // 可选的会话描述字段格式不一致时，不丢弃整条任务记录。
    struct MetadataText: Decodable {
        let value: String?
        init(from decoder: Decoder) throws { value = try? decoder.singleValueContainer().decode(String.self) }
    }

    struct Spawn: Decodable {
        var parent_thread_id: String?
        var agent_nickname: MetadataText?
        var agent_role: MetadataText?
    }

    struct Subagent: Decodable { var thread_spawn: Spawn? }

    struct Source: Decodable {
        var subagent: Subagent?
        var isCLI = false
        enum CodingKeys: String, CodingKey { case subagent }
        init(from decoder: Decoder) throws {
            if let name = try? decoder.singleValueContainer().decode(String.self) {
                isCLI = name == "cli" || name == "exec"
                return
            }
            guard let values = try? decoder.container(keyedBy: CodingKeys.self) else { return }
            subagent = try? values.decode(Subagent.self, forKey: .subagent)
        }
    }

    struct Item: Decodable {
        var id: String?
        var type: String?
        var tool: MetadataText?
        var status: String?
        var exit_code: Int?

        var toolPhase: CodexMetricPhase? {
            switch type {
            case "CommandExecution": return .command
            case "McpToolCall": return .mcp
            case "CollabAgentToolCall": return tool?.value == "wait" ? .agentWait : .tool
            case "DynamicToolCall": return .tool
            case "FileChange": return .fileChange
            case "WebSearch": return .webSearch
            default: return nil
            }
        }
    }

    struct ThreadSettings: Decodable {
        let service_tier: MetadataText?
    }

    struct Payload: Decodable {
        var thread_settings: ThreadSettings?
        var item: Item?
        var effort: MetadataText?
        var type: String?
        var id: String?
        var model: String?
        var model_provider: String?
        var parent_thread_id: String?
        var source: Source?
        var response_id: String?
        var started_at_ms: Int64?
        var completed_at_ms: Int64?
        var thread_id: String?
        var turn_id: String?
        var call_id: String?
        var exit_code: Int?
        var success: Bool?
        var isBlocking: Bool?
        var role: String?
        var name: String?
        var namespace: MetadataText?
        var status: String?
        var usage: Usage?
        var info: Info?
        var rate_limits: Limits?
        var subagent_history_start_ordinal: Int?
        var cwd: MetadataText?
        var agent_nickname: MetadataText?
        var agent_role: MetadataText?

        var toolPhase: CodexMetricPhase {
            switch name {
            case "wait_agent", "wait_for_agent": return .agentWait
            case "wait" where namespace?.value == "collaboration": return .agentWait
            case "exec_command", "write_stdin", "shell": return .command
            case "apply_patch": return .fileChange
            case "web_search": return .webSearch
            default:
                if type == "local_shell_call" { return .command }
                if name?.hasPrefix("mcp__") == true || namespace?.value?.hasPrefix("mcp__") == true { return .mcp }
                return .tool
            }
        }
    }
}
