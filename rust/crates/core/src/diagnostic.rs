//! 第 5 版事件信封与 SSH 建连诊断模型（测试结果与正式关闭共用）。

use serde_json::Map;
use serde_json::Value;
use serde_json::json;

/// 当前事件信封版本：与 `common/events.schema.json` 的 `ver.const` 同步。
pub(crate) const EVENT_VERSION: u32 = 5;

/// 统一构造 v5 信封：正式通道、测试通道与宿主本地装配失败事件共用。
pub fn event_envelope(type_name: &str, payload: Value) -> Value {
    json!({
        "ver": EVENT_VERSION,
        "type": type_name,
        "payload": payload,
    })
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Stage {
    Config,
    Resolve,
    Connect,
    Proxy,
    Forward,
    Handshake,
    HostKey,
    Auth,
    Channel,
    Pty,
    Shell,
}

impl Stage {
    pub(crate) fn as_str(self) -> &'static str {
        match self {
            Self::Config => "config",
            Self::Resolve => "resolve",
            Self::Connect => "connect",
            Self::Proxy => "proxy",
            Self::Forward => "forward",
            Self::Handshake => "handshake",
            Self::HostKey => "host_key",
            Self::Auth => "auth",
            Self::Channel => "channel",
            Self::Pty => "pty",
            Self::Shell => "shell",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Role {
    Target,
    Hop,
    Proxy,
}

impl Role {
    pub(crate) fn as_str(self) -> &'static str {
        match self {
            Self::Target => "target",
            Self::Hop => "hop",
            Self::Proxy => "proxy",
        }
    }
}

/// 失败/进度所指向的节点：主机与端口只保存解析后的地址字段。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct NodeInfo {
    pub role: Role,
    pub hop_index: Option<u32>,
    pub host: String,
    pub port: u16,
}

impl NodeInfo {
    pub(crate) fn target(host: impl Into<String>, port: u16) -> Self {
        Self {
            role: Role::Target,
            hop_index: None,
            host: host.into(),
            port,
        }
    }

    /// `index` 为实际展开顺序中的跳数，从 1 开始。
    pub(crate) fn hop(index: u32, host: impl Into<String>, port: u16) -> Self {
        Self {
            role: Role::Hop,
            hop_index: Some(index),
            host: host.into(),
            port,
        }
    }

    pub(crate) fn proxy(host: impl Into<String>, port: u16) -> Self {
        Self {
            role: Role::Proxy,
            hop_index: None,
            host: host.into(),
            port,
        }
    }

    /// 将节点与阶段平铺写入 payload。
    pub(crate) fn write_payload(&self, payload: &mut Map<String, Value>, stage: Stage) {
        payload.insert("role".into(), json!(self.role.as_str()));
        if let Some(index) = self.hop_index {
            payload.insert("hop_index".into(), json!(index));
        }
        if !self.host.is_empty() {
            payload.insert("host".into(), json!(self.host));
        }
        if self.port != 0 {
            payload.insert("port".into(), json!(self.port));
        }
        payload.insert("stage".into(), json!(stage.as_str()));
    }
}

/// 稳定的失败原因分类。文本详情只放固定安全说明，不拼接凭据或原始配置。
#[derive(Debug, Clone)]
pub(crate) struct Diagnostic {
    pub code: i32,
    pub kind: &'static str,
    pub stage: Stage,
    pub role: Role,
    pub hop_index: Option<u32>,
    pub host: Option<String>,
    pub port: Option<u16>,
    pub auth_method: Option<&'static str>,
    pub detail: Option<&'static str>,
    pub agent_reason: Option<&'static str>,
    pub key_reason: Option<&'static str>,
    pub known_kind: Option<&'static str>,
    pub rejected: Option<bool>,
}

impl Diagnostic {
    pub(crate) fn new(code: i32, kind: &'static str, stage: Stage, role: Role) -> Self {
        Self {
            code,
            kind,
            stage,
            role,
            hop_index: None,
            host: None,
            port: None,
            auth_method: None,
            detail: safe_detail(kind),
            agent_reason: None,
            key_reason: None,
            known_kind: None,
            rejected: None,
        }
    }

    pub(crate) fn with_node(mut self, node: &NodeInfo) -> Self {
        self.role = node.role;
        self.hop_index = node.hop_index;
        if !node.host.is_empty() {
            self.host = Some(node.host.clone());
        }
        if node.port != 0 {
            self.port = Some(node.port);
        }
        self
    }

    pub(crate) fn with_auth_method(mut self, method: &'static str) -> Self {
        self.auth_method = Some(method);
        self
    }

    pub(crate) fn with_agent_reason(mut self, reason: &'static str) -> Self {
        self.agent_reason = Some(reason);
        self
    }


    pub(crate) fn with_host_key(mut self, known_kind: &'static str, rejected: bool) -> Self {
        self.known_kind = Some(known_kind);
        self.rejected = Some(rejected);
        self
    }

    /// 仅在适用时输出可选字段，不为展示伪造缺失字段。
    pub(crate) fn to_json(&self) -> Value {
        let mut map = Map::new();
        map.insert("code".into(), json!(self.code));
        map.insert("kind".into(), json!(self.kind));
        map.insert("stage".into(), json!(self.stage.as_str()));
        map.insert("role".into(), json!(self.role.as_str()));
        if let Some(index) = self.hop_index {
            map.insert("hop_index".into(), json!(index));
        }
        if let Some(host) = self.host.as_deref().filter(|host| !host.is_empty()) {
            map.insert("host".into(), json!(host));
        }
        if let Some(port) = self.port {
            map.insert("port".into(), json!(port));
        }
        if let Some(method) = self.auth_method {
            map.insert("auth_method".into(), json!(method));
        }
        if let Some(detail) = self.detail {
            map.insert("detail".into(), json!(detail));
        }
        if let Some(reason) = self.agent_reason {
            map.insert("agent_reason".into(), json!(reason));
        }
        if let Some(reason) = self.key_reason {
            map.insert("key_reason".into(), json!(reason));
        }
        if let Some(known_kind) = self.known_kind {
            map.insert("known_kind".into(), json!(known_kind));
        }
        if let Some(rejected) = self.rejected {
            map.insert("rejected".into(), json!(rejected));
        }
        Value::Object(map)
    }

    /// 测试结果/进度用的平铺节点字段。
    pub(crate) fn write_flat_payload(&self, payload: &mut Map<String, Value>) {
        payload.insert("role".into(), json!(self.role.as_str()));
        if let Some(index) = self.hop_index {
            payload.insert("hop_index".into(), json!(index));
        }
        if let Some(host) = self.host.as_deref().filter(|host| !host.is_empty()) {
            payload.insert("host".into(), json!(host));
        }
        if let Some(port) = self.port {
            payload.insert("port".into(), json!(port));
        }
        payload.insert("stage".into(), json!(self.stage.as_str()));
    }
}

/// 固定安全说明：不包含主机地址原文、错误库详情或任何凭据。
fn safe_detail(kind: &str) -> Option<&'static str> {
    match kind {
        "invalid_config" => Some("连接配置无效"),
        "key_read" => Some("读取私钥失败"),
        "credential_read" => Some("读取本地凭据失败"),
        "dns" => Some("无法解析主机名"),
        "refused" => Some("目标主机拒绝连接"),
        "unreachable" => Some("目标主机不可达"),
        "timeout" => Some("网络阶段超时"),
        "proxy" => Some("代理连接或协商失败"),
        "forward" => Some("转发通道打开失败"),
        "key_exchange" => Some("SSH 算法协商失败"),
        "handshake" => Some("SSH 握手失败"),
        "host_key" => Some("主机密钥校验未通过"),
        "auth_rejected" => Some("服务器拒绝身份认证"),
        "auth_failed" => Some("身份认证未通过"),
        "rsa_sha2" => Some("服务器不支持 RSA SHA-2 签名"),
        "key_format" => Some("私钥格式不受支持或文件已损坏"),
        "key_passphrase_required" => Some("请输入私钥口令"),
        "key_decrypt" => Some("私钥解密失败，请检查口令和文件"),
        "agent" => Some("ssh-agent 认证失败"),
        "other" => Some("连接失败"),
        _ => None,
    }
}
