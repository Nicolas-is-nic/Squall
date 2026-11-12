//! ~/.ssh/config 只读解析（对齐 macOS SshConfigParser：Host/HostName/User/Port/IdentityFile/ProxyJump）
//! 条目在管理器独立分组展示，点击即连；ProxyJump 递归展开为 cfg_json 的 hops 数组

use serde::Serialize;
use std::collections::HashSet;
use std::path::PathBuf;

#[derive(Debug, Clone, Serialize)]
pub struct SshConfigEntry {
    pub alias: String,
    pub host_name: Option<String>,
    pub user: Option<String>,
    pub port: Option<u16>,
    /// 读好的私钥内容（连接时直接使用；读不到为 None）
    pub identity_key: Option<String>,
    /// ProxyJump 展开的跳板链（cfg_json hops 格式）
    pub hops: Vec<serde_json::Value>,
    /// 原始 ProxyJump 串（展示用）
    pub proxy_jump: Option<String>,
}

/// 中间解析形态（跳板展开前）
#[derive(Debug, Clone, Default)]
struct RawEntry {
    alias: String,
    host_name: Option<String>,
    user: Option<String>,
    port: Option<u16>,
    identity_file: Option<String>,
    proxy_jump: Option<String>,
}

impl RawEntry {
    fn effective_host(&self) -> String {
        self.host_name.clone().unwrap_or_else(|| self.alias.clone())
    }
}

/// 解析默认位置的 ~/.ssh/config（Windows: %USERPROFILE%\.ssh\config）
pub fn load_default() -> Vec<SshConfigEntry> {
    let Some(home) = home_dir() else { return Vec::new() };
    let Ok(text) = std::fs::read_to_string(home.join(".ssh").join("config")) else {
        return Vec::new();
    };
    expand(parse(&text))
}

fn home_dir() -> Option<PathBuf> {
    #[cfg(windows)]
    {
        std::env::var("USERPROFILE").ok().map(PathBuf::from)
    }
    #[cfg(not(windows))]
    {
        std::env::var("HOME").ok().map(PathBuf::from)
    }
}

/// 文本解析（大小写不敏感关键字；Host 行展开为多个别名；通配别名跳过）
fn parse(text: &str) -> Vec<RawEntry> {
    let mut result: Vec<RawEntry> = Vec::new();
    let mut current: Vec<RawEntry> = Vec::new();

    for raw_line in text.lines() {
        let line = raw_line.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        let (key_raw, value) = match line.split_once(char::is_whitespace) {
            Some((k, v)) => (k, v.trim()),
            None => (line, ""),
        };
        let key = key_raw.to_lowercase();
        match key.as_str() {
            "host" => {
                result.append(&mut current);
                for alias in value.split_whitespace() {
                    if !alias.contains('*') {
                        current.push(RawEntry { alias: alias.to_string(), ..Default::default() });
                    }
                }
            }
            "hostname" => apply(&mut current, |e| e.host_name = Some(value.to_string())),
            "user" => apply(&mut current, |e| e.user = Some(value.to_string())),
            "port" => apply(&mut current, |e| e.port = value.parse().ok()),
            "identityfile" => apply(&mut current, |e| {
                let path = if let Some(rest) = value.strip_prefix('~') {
                    home_dir()
                        .map(|h| h.join(rest.trim_start_matches(['/','\\'])))
                        .unwrap_or_else(|| PathBuf::from(value))
                } else {
                    PathBuf::from(value)
                };
                e.identity_file = Some(path.to_string_lossy().into_owned());
            }),
            "proxyjump" => apply(&mut current, |e| e.proxy_jump = Some(value.to_string())),
            _ => {} // 范围外关键字忽略
        }
    }
    result.append(&mut current);
    result
}

fn apply(entries: &mut [RawEntry], mutate: impl Fn(&mut RawEntry)) {
    for entry in entries.iter_mut() {
        mutate(entry);
    }
}



/// 读私钥内容 + ProxyJump 递归展开为 hops（visited 防环）
fn expand(raw: Vec<RawEntry>) -> Vec<SshConfigEntry> {
    let all = raw.clone();
    raw.into_iter()
        .map(|entry| {
            let identity_key = entry
                .identity_file
                .as_deref()
                .and_then(|path| std::fs::read_to_string(path).ok());
            let mut visited: HashSet<String> = HashSet::new();
            let hops = expand_jumps(entry.proxy_jump.as_deref(), &all, &mut visited);
            SshConfigEntry {
                alias: entry.alias.clone(),
                host_name: entry.host_name,
                user: entry.user,
                port: entry.port,
                identity_key,
                hops,
                proxy_jump: entry.proxy_jump,
            }
        })
        .collect()
}

/// proxy_jump（user@host:port）解析
fn parse_jump(input: &str) -> Option<(String, Option<u16>, Option<String>)> {
    let text = input.trim();
    if text.is_empty() || text.starts_with('#') {
        return None;
    }
    let (username, rest) = match text.split_once('@') {
        Some((user, rest)) => (Some(user.to_string()), rest.to_string()),
        None => (None, text.to_string()),
    };
    let (host, port) = match rest.rsplit_once(':') {
        Some((host, port_str)) if !port_str.contains('/') => match port_str.parse::<u16>() {
            Ok(p) => (host.to_string(), Some(p)),
            Err(_) => (rest.clone(), None),
        },
        _ => (rest.clone(), None),
    };
    if host.is_empty() {
        return None;
    }
    Some((host, port, username))
}

/// 递归展开跳板（跳板身份取 config 同名条目；缺失降级 agent）
fn expand_jumps(
    jump: Option<&str>,
    all: &[RawEntry],
    visited: &mut HashSet<String>,
) -> Vec<serde_json::Value> {
    let Some(jump) = jump else { return Vec::new() };
    let Some((target, port, username)) = parse_jump(jump) else { return Vec::new() };
    if !visited.insert(target.clone()) {
        return Vec::new(); // 成环，跳过
    }
    // 跳板目标优先按 config 条目解析（自带认证与下一级跳板），无条目按字面直连
    let entry = all.iter().find(|e| e.alias == target);
    let host = entry.map(|e| e.effective_host()).unwrap_or(target.clone());
    let port = port.or_else(|| entry.and_then(|e| e.port)).unwrap_or(22);
    let username = username
        .or_else(|| entry.and_then(|e| e.user.clone()))
        .or_else(|| std::env::var("USERNAME").ok())
        .unwrap_or_default();
    let auth = entry
        .and_then(|e| e.identity_file.as_deref())
        .and_then(|path| std::fs::read_to_string(path).ok())
        .map(|key| serde_json::json!({ "Key": { "private_key": key } }))
        .unwrap_or_else(|| serde_json::json!("Agent"));
    let mut hops = expand_jumps(entry.and_then(|e| e.proxy_jump.as_deref()), all, visited);
    hops.push(serde_json::json!({
        "host": host,
        "port": port,
        "username": username,
        "auth": auth,
        "known_hosts_path": null,
    }));
    hops
}
