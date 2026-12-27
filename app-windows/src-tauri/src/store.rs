//! Windows 端本地数据：书签、空文件夹与设置。
//!
//! 字段与 macOS 书签保持同名，便于跨端导入导出。
//! 密码不落明文：`secret` 存核心 AES-GCM 密文，密钥由本机 salt 派生。

use serde::Deserialize;
use serde::Serialize;
use serde_json::Value;
use squall_core::ssh::{SshAuth, SshConfig, SshHop};
use std::collections::HashMap;
use std::collections::HashSet;
use std::fs;
use std::path::Path;
use std::path::PathBuf;
use std::sync::Mutex;

pub mod workspace;

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Bookmark {
    #[serde(default)]
    pub id: String,
    #[serde(default)]
    pub title: String,
    #[serde(default)]
    pub host: String,
    #[serde(default)]
    pub port: u16,
    #[serde(default)]
    pub username: String,
    /// 认证方式："password" | "key" | "agent"
    #[serde(default = "default_auth_kind")]
    pub auth_kind: String,
    /// 私钥路径（authKind=key 时有效）
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub key_path: Option<String>,
    #[serde(default)]
    pub category: String,
    #[serde(default)]
    pub tags: Vec<String>,
    /// 跳板链：有序书签 id（连接时递归解析，认证跟随被引用书签）
    #[serde(default)]
    pub hops: Vec<String>,
    /// 连接代理（"socks5://host:port" / "http://host:port"；空 = 直连）
    #[serde(default)]
    pub proxy: String,
    /// 书签级保活秒数（None/0 = 跟随全局设置）
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub keepalive_interval: Option<u32>,
    /// 创建时间（Unix 秒；列表倒序依据）
    #[serde(default)]
    pub created_at: f64,
    /// 最近一次连接成功时间（Unix 秒；RECENT 排序依据，None = 从未连接成功）
    ///
    /// 连接成功（session_opened）后由 mark_bookmark_connected 回填；导入导出跨机携带，
    /// 但导入的「更新」分支保留本机值（连接历史是本机行为）。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_connected_at: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub secret: Option<String>,
    #[serde(default)]
    pub has_password: bool,
}

fn default_auth_kind() -> String {
    "password".to_string()
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Settings {
    #[serde(default = "default_font_size")]
    pub font_size: u16,
    #[serde(default = "default_scrollback")]
    pub scrollback: u32,
    #[serde(default = "default_theme")]
    pub theme: String,
    #[serde(default = "default_light_terminal_theme")]
    pub light_terminal_theme: String,
    #[serde(default = "default_dark_terminal_theme")]
    pub dark_terminal_theme: String,
    #[serde(default = "default_cursor_style")]
    pub cursor_style: String,
    #[serde(default)]
    pub cursor_blink: bool,
    #[serde(default = "default_terminal_type")]
    pub terminal_type: String,
    #[serde(default = "default_ssh_ready_timeout")]
    pub ssh_ready_timeout: u64,
    #[serde(default = "default_keepalive_interval")]
    pub keepalive_interval: u64,
    #[serde(default = "default_keepalive_count")]
    pub keepalive_count: u32,
    #[serde(default = "default_local_shell")]
    pub local_shell: String,
    #[serde(default = "default_language")]
    pub language: String,
    #[serde(default)]
    pub sftp_show_hidden: bool,
    #[serde(default = "default_drag_drop")]
    pub drag_drop: String,
    #[serde(default)]
    pub external_editor: String,
    #[serde(default)]
    pub start_directory_local: String,
    #[serde(default = "default_true")]
    pub sftp_auto_refresh: bool,
    /// 双击文件即传输（对齐 macOS 1.0.2，默认关闭）
    #[serde(default)]
    pub sftp_dbl_click_transfer: bool,
    #[serde(default = "default_true")]
    pub show_size: bool,
    #[serde(default = "default_true")]
    pub show_mtime: bool,
    #[serde(default)]
    pub global_proxy: bool,
    #[serde(default)]
    pub default_proxy: String,
    #[serde(default = "default_true")]
    pub auto_reconnect: bool,
    /// 一次性迁移标记：老版本 keepalive 上限默认 10，已迁到 3 后置 true（防止反复覆盖手改值）
    #[serde(default)]
    pub keepalive_migrated: bool,
}

impl Default for Settings {
    fn default() -> Self {
        Self {
            font_size: default_font_size(),
            scrollback: default_scrollback(),
            theme: default_theme(),
            light_terminal_theme: default_light_terminal_theme(),
            dark_terminal_theme: default_dark_terminal_theme(),
            cursor_style: default_cursor_style(),
            cursor_blink: false,
            terminal_type: default_terminal_type(),
            ssh_ready_timeout: default_ssh_ready_timeout(),
            keepalive_interval: default_keepalive_interval(),
            keepalive_count: default_keepalive_count(),
            local_shell: default_local_shell(),
            language: default_language(),
            sftp_show_hidden: false,
            drag_drop: default_drag_drop(),
            external_editor: String::new(),
            start_directory_local: String::new(),
            sftp_auto_refresh: true,
            sftp_dbl_click_transfer: false,
            show_size: true,
            show_mtime: true,
            global_proxy: false,
            default_proxy: String::new(),
            auto_reconnect: true,
            keepalive_migrated: false,
        }
    }
}

fn default_font_size() -> u16 {
    14
}

fn default_scrollback() -> u32 {
    3000
}

fn default_theme() -> String {
    "system".to_string()
}

fn default_light_terminal_theme() -> String {
    "paperLight".to_string()
}

fn default_dark_terminal_theme() -> String {
    "amberDark".to_string()
}

impl Settings {
    fn normalize_themes(&mut self) {
        if !matches!(self.theme.as_str(), "system" | "light" | "dark") {
            self.theme = default_theme();
        }
        if !matches!(self.light_terminal_theme.as_str(), "paperLight" | "amberDark") {
            self.light_terminal_theme = default_light_terminal_theme();
        }
        if !matches!(self.dark_terminal_theme.as_str(), "paperLight" | "amberDark") {
            self.dark_terminal_theme = default_dark_terminal_theme();
        }
    }
}

fn default_cursor_style() -> String {
    "block".to_string()
}

fn default_terminal_type() -> String {
    "xterm-256color".to_string()
}

fn default_ssh_ready_timeout() -> u64 {
    50_000
}

fn default_keepalive_interval() -> u64 {
    10_000
}

fn default_keepalive_count() -> u32 {
    3
}

fn default_local_shell() -> String {
    #[cfg(windows)]
    {
        "cmd.exe".to_string()
    }
    #[cfg(not(windows))]
    {
        "/bin/zsh".to_string()
    }
}

fn default_language() -> String {
    "system".to_string()
}

fn default_drag_drop() -> String {
    "ask".to_string()
}

fn default_true() -> bool {
    true
}

/// 导入结果（字段名与前端 camelCase 对齐）
#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ImportOutcome {
    pub added: usize,
    pub updated: usize,
    pub dropped_hops: usize,
}

/// 隧道配置（持久化形态；serde 字段对齐 macOS TunnelConfig 的 CodingKeys）
#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
#[serde(default)]
pub struct TunnelConfig {
    pub id: String,
    /// L / R / D
    pub kind: String,
    pub name: String,
    pub bind_host: String,
    pub bind_port: u16,
    pub dest_host: String,
    pub dest_port: u16,
    /// 绑定的书签 host（保留字段，两端一致）
    pub bookmark_host: Option<String>,
}

impl Default for TunnelConfig {
    fn default() -> Self {
        Self {
            id: String::new(),
            kind: "L".into(),
            name: String::new(),
            bind_host: "127.0.0.1".into(),
            bind_port: 0,
            dest_host: String::new(),
            dest_port: 22,
            bookmark_host: None,
        }
    }
}

/// 快速命令条目（1.3.0 侧栏化；folder_id 为空 = 根级散命令）
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct QuickCommand {
    #[serde(default)]
    pub id: String,
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub command: String,
    /// 所属文件夹 id（空 = 根级；删除文件夹时子命令回根级，不级联删）
    #[serde(default)]
    pub folder_id: Option<String>,
    /// 发送后自动回车（默认 true，旧数据等价）
    // 显式 rename：rename_all 只按段首大写，会把 append_nl 折叠成 appendNl，
    // 与前端 appendNL 错配（后者会导致整链静默失效）
    #[serde(rename = "appendNL", default = "default_true")]
    pub append_nl: bool,
}

/// 快速命令文件夹（一层，不嵌套）
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct QuickCommandFolder {
    #[serde(default)]
    pub id: String,
    #[serde(default)]
    pub name: String,
}

/// 快速命令库快照（quick_commands.json 顶层结构，命令与文件夹同文件单次写盘）
#[derive(Clone, Debug, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct QuickData {
    #[serde(default)]
    pub commands: Vec<QuickCommand>,
    #[serde(default)]
    pub folders: Vec<QuickCommandFolder>,
}

/// 测试装配失败：在拨号前给出可定位的配置/凭据诊断（`ssh_test_result` 的 diagnostic 与平铺节点字段）。
#[derive(Debug, Clone, PartialEq)]
pub struct TestConfigError {
    pub code: i32,
    pub kind: &'static str,
    pub role: &'static str,
    pub hop_index: Option<u32>,
    pub host: Option<String>,
    pub port: Option<u16>,
    pub auth_method: Option<&'static str>,
    pub key_reason: Option<&'static str>,
    pub detail: Option<&'static str>,
}

impl TestConfigError {
    /// `diagnostic` 对象（`common/events.schema.json` 的 `ssh_diagnostic`）。
    pub fn diagnostic_json(&self) -> Value {
        let mut map = serde_json::Map::new();
        map.insert("code".into(), serde_json::json!(self.code));
        map.insert("kind".into(), serde_json::json!(self.kind));
        map.insert("stage".into(), serde_json::json!("config"));
        map.insert("role".into(), serde_json::json!(self.role));
        if let Some(index) = self.hop_index {
            map.insert("hop_index".into(), serde_json::json!(index));
        }
        if let Some(host) = self.host.as_deref().filter(|host| !host.is_empty()) {
            map.insert("host".into(), serde_json::json!(host));
        }
        if let Some(port) = self.port {
            map.insert("port".into(), serde_json::json!(port));
        }
        if let Some(method) = self.auth_method {
            map.insert("auth_method".into(), serde_json::json!(method));
        }
        if let Some(reason) = self.key_reason {
            map.insert("key_reason".into(), serde_json::json!(reason));
        }
        if let Some(detail) = self.detail {
            map.insert("detail".into(), serde_json::json!(detail));
        }
        Value::Object(map)
    }
}

pub struct Store {
    dir: PathBuf,
    bookmarks: Mutex<Vec<Bookmark>>,
    folders: Mutex<Vec<String>>,
    settings: Mutex<Settings>,
    /// 隧道配置（tunnels.json，格式对齐 macOS TunnelConfig）
    tunnels: Mutex<Vec<TunnelConfig>>,
    /// 快速命令库（quick_commands.json，1.3.0；与书签同 data_dir 体系）
    quick: Mutex<QuickData>,
    workspace_lock: Mutex<()>,
    secret_ready: bool,
}

impl Store {
    pub fn new() -> Self {
        Self::open(data_dir())
    }

    /// 指定数据目录打开（单测注入临时目录；生产走 data_dir）
    pub fn open(dir: PathBuf) -> Self {
        let bookmarks = load_json(&dir.join("bookmarks.json")).unwrap_or_default();
        let folders: Vec<String> = load_json(&dir.join("folders.json")).unwrap_or_default();
        let mut settings: Settings = load_json(&dir.join("settings.json")).unwrap_or_default();
        settings.normalize_themes();
        // 一次性迁移：老版本 Windows 端 keepalive 上限默认 10（约 100s 才判死），
        // 与共享核心默认 3 不一致。迁移后立即落盘并置标记，用户之后显式改回 10 不会被再次覆盖。
        if !settings.keepalive_migrated {
            if settings.keepalive_count == 10 {
                settings.keepalive_count = 3;
            }
            settings.keepalive_migrated = true;
            let _ = write_json(&dir.join("settings.json"), &settings);
        }
        let tunnels: Vec<TunnelConfig> = load_json(&dir.join("tunnels.json")).unwrap_or_default();
        // 快速命令库：单文件含命令与文件夹（1.3.0；旧 localStorage 由前端一次性迁移）
        let quick: QuickData = load_json(&dir.join("quick_commands.json")).unwrap_or_default();
        let secret_ready = init_secret(&dir);
        Self {
            dir,
            bookmarks: Mutex::new(bookmarks),
            folders: Mutex::new(normalize_folders(folders)),
            settings: Mutex::new(settings),
            tunnels: Mutex::new(tunnels),
            quick: Mutex::new(quick),
            workspace_lock: Mutex::new(()),
            secret_ready,
        }
    }

    /// 测试注入原始书签（绕过保存过滤，用于构造循环/失效引用与损坏密文）。
    #[cfg(test)]
    pub(crate) fn push_raw_bookmark(&self, bookmark: Bookmark) {
        self.bookmarks.lock().unwrap().push(bookmark);
    }

    pub fn list_tunnels(&self) -> Vec<TunnelConfig> {
        self.tunnels.lock().unwrap().clone()
    }

    pub fn save_tunnel(&self, config: TunnelConfig) -> Vec<TunnelConfig> {
        let mut list = self.tunnels.lock().unwrap();
        match list.iter().position(|item| item.id == config.id) {
            Some(idx) => list[idx] = config,
            None => list.push(config),
        }
        let out = list.clone();
        let _ = write_json(&self.dir.join("tunnels.json"), &out);
        out
    }

    pub fn delete_tunnel(&self, id: String) -> Vec<TunnelConfig> {
        let mut list = self.tunnels.lock().unwrap();
        list.retain(|item| item.id != id);
        let out = list.clone();
        let _ = write_json(&self.dir.join("tunnels.json"), &out);
        out
    }

    // MARK: - 快速命令库（1.3.0；命令与文件夹同文件单次写盘）

    pub fn list_quick(&self) -> QuickData {
        self.quick.lock().unwrap().clone()
    }

    /// 保存命令：按 id upsert（id 空则生成）；名称为空拒绝
    pub fn save_quick_command(&self, mut item: QuickCommand) -> Result<QuickData, String> {
        item.name = item.name.trim().to_string();
        item.command = item.command.trim().to_string();
        if item.name.is_empty() {
            return Err("命令名称不能为空".into());
        }
        let mut data = self.quick.lock().unwrap();
        if item.id.is_empty() {
            item.id = new_id();
            data.commands.push(item);
        } else if let Some(existing) = data.commands.iter_mut().find(|c| c.id == item.id) {
            *existing = item;
        } else {
            data.commands.push(item);
        }
        let out = data.clone();
        self.persist_quick(&out)?;
        Ok(out)
    }

    pub fn delete_quick_command(&self, id: &str) -> Result<QuickData, String> {
        let mut data = self.quick.lock().unwrap();
        data.commands.retain(|c| c.id != id);
        let out = data.clone();
        self.persist_quick(&out)?;
        Ok(out)
    }

    /// 保存文件夹：按 id upsert（重命名只改名，不动命令归属）；不校验重名（对齐 macOS）
    pub fn save_quick_folder(&self, mut folder: QuickCommandFolder) -> Result<QuickData, String> {
        folder.name = folder.name.trim().to_string();
        if folder.name.is_empty() {
            return Err("文件夹名不能为空".into());
        }
        let mut data = self.quick.lock().unwrap();
        if folder.id.is_empty() {
            folder.id = new_id();
            data.folders.push(folder);
        } else if let Some(existing) = data.folders.iter_mut().find(|f| f.id == folder.id) {
            *existing = folder;
        } else {
            data.folders.push(folder);
        }
        let out = data.clone();
        self.persist_quick(&out)?;
        Ok(out)
    }

    /// 删除文件夹：子命令 folderId 置空回根级，不级联删命令（对齐 macOS P1-5）
    pub fn delete_quick_folder(&self, id: &str) -> Result<QuickData, String> {
        let mut data = self.quick.lock().unwrap();
        data.folders.retain(|f| f.id != id);
        for item in data.commands.iter_mut() {
            if item.folder_id.as_deref() == Some(id) {
                item.folder_id = None;
            }
        }
        let out = data.clone();
        self.persist_quick(&out)?;
        Ok(out)
    }

    fn persist_quick(&self, data: &QuickData) -> Result<(), String> {
        write_json(&self.dir.join("quick_commands.json"), data)
    }

    // MARK: - RECENT 回填（1.3.0：连接成功时间）

    /// 记录一次连接成功：就地更新时间并落盘；书签已删则静默忽略
    pub fn mark_connected(&self, id: &str) -> Result<(), String> {
        let mut items = self.bookmarks.lock().unwrap();
        let Some(item) = items.iter_mut().find(|b| b.id == id) else {
            return Ok(());
        };
        item.last_connected_at = Some(now_secs());
        drop(items);
        self.persist_bookmarks()
    }

    pub fn list_bookmarks(&self) -> Vec<Bookmark> {
        let mut items = self.bookmarks.lock().unwrap().clone();
        for item in &mut items {
            item.has_password = item.secret.is_some();
            item.secret = None;
        }
        // 与 macOS 一致：创建时间倒序，同时间按标题
        items.sort_by(|a, b| {
            b.created_at
                .partial_cmp(&a.created_at)
                .unwrap_or(std::cmp::Ordering::Equal)
                .then_with(|| a.title.to_lowercase().cmp(&b.title.to_lowercase()))
        });
        items
    }

    pub fn save_bookmark(
        &self,
        mut item: Bookmark,
        password: Option<String>,
    ) -> Result<Bookmark, String> {
        item.host = item.host.trim().to_string();
        item.username = item.username.trim().to_string();
        item.title = item.title.trim().to_string();
        item.category = item.category.trim().to_string();
        item.proxy = item.proxy.trim().to_string();
        if item.host.is_empty() {
            return Err("主机不能为空".into());
        }
        if item.title.is_empty() {
            item.title = item.host.clone();
        }
        if item.port == 0 {
            item.port = 22;
        }
        if item.id.is_empty() {
            item.id = new_id();
        }
        if item.created_at <= 0.0 {
            item.created_at = now_secs();
        }
        if !matches!(item.auth_kind.as_str(), "password" | "key" | "agent") {
            item.auth_kind = default_auth_kind();
        }
        item.key_path = item
            .key_path
            .map(|path| path.trim().to_string())
            .filter(|path| !path.is_empty());
        item.keepalive_interval = item.keepalive_interval.filter(|secs| *secs > 0);

        // 跳板：去重、去自引用、丢弃已失效引用（与 macOS 保存口径一致）
        {
            let items = self.bookmarks.lock().unwrap();
            let valid: HashSet<&str> = items.iter().map(|b| b.id.as_str()).collect();
            let mut seen: HashSet<String> = HashSet::new();
            let mut hops: Vec<String> = Vec::new();
            for id in item.hops.iter() {
                if id == &item.id {
                    continue;
                }
                if !seen.insert(id.clone()) {
                    continue;
                }
                let exists = id == &item.id || valid.contains(id.as_str());
                if exists {
                    hops.push(id.clone());
                }
            }
            item.hops = hops;
        }

        // 认证方式切换不得跨方式继承密文（R03）：只有已存在书签、认证方式未变且未提交新值时才保留原凭据。
        let existing_secret = self
            .bookmarks
            .lock()
            .unwrap()
            .iter()
            .find(|b| b.id == item.id)
            .map(|b| (b.auth_kind.clone(), b.secret.clone()));
        match password {
            Some(pw) => {
                if item.auth_kind == "agent" || pw.is_empty() {
                    // agent 不保存凭据；空密码/空口令按 macOS 口径清空旧值
                    item.secret = None;
                } else {
                    if !self.secret_ready {
                        return Err("凭据模块不可用，无法保存密码".into());
                    }
                    let blob = squall_core::secret::encrypt(&pw).map_err(|e| e.message)?;
                    item.secret = Some(blob);
                }
            }
            None => {
                item.secret = match existing_secret {
                    Some((kind, secret)) if kind == item.auth_kind && item.auth_kind != "agent" => secret,
                    _ => None,
                };
            }
        }
        item.has_password = item.secret.is_some();
        // 连接历史本机维护：编辑保存一律沿用既有值（前端草稿不参与，避免丢字段清零）
        item.last_connected_at = self
            .bookmarks
            .lock()
            .unwrap()
            .iter()
            .find(|b| b.id == item.id)
            .and_then(|b| b.last_connected_at);
        {
            let mut items = self.bookmarks.lock().unwrap();
            if let Some(existing) = items.iter_mut().find(|b| b.id == item.id) {
                *existing = item.clone();
            } else {
                items.push(item.clone());
            }
        }
        self.persist_bookmarks()?;
        let mut result = item;
        result.secret = None;
        Ok(result)
    }

    /// 读取已存目标凭据：空串表示确认未保存，读取或解密失败以带错误码的拒绝表示（R02）。
    pub fn bookmark_password(&self, id: &str) -> Result<String, squall_core::error::ScError> {
        use squall_core::error::codes;
        let blob = {
            let items = self.bookmarks.lock().unwrap();
            let item = items
                .iter()
                .find(|b| b.id == id)
                .ok_or_else(|| squall_core::error::ScError::new(codes::INVALID_ARG, "书签不存在"))?;
            if item.auth_kind == "agent" {
                return Ok(String::new());
            }
            match item.secret.as_ref() {
                Some(blob) => blob.clone(),
                // 确认未保存：空串不是读取错误
                None => return Ok(String::new()),
            }
        };
        let plain = squall_core::secret::decrypt(&blob)?;
        Ok(plain.as_str().to_string())
    }

    pub fn delete_bookmark(&self, id: &str) -> Result<(), String> {
        {
            let mut items = self.bookmarks.lock().unwrap();
            items.retain(|b| b.id != id);
        }
        self.persist_bookmarks()
    }

    // MARK: - 空文件夹（文件夹 = category 分组视图，无实体表）

    pub fn list_folders(&self) -> Vec<String> {
        self.folders.lock().unwrap().clone()
    }

    pub fn add_folder(&self, name: &str) -> Result<Vec<String>, String> {
        let trimmed = name.trim();
        if trimmed.is_empty() {
            return Err("文件夹名不能为空".into());
        }
        {
            let items = self.bookmarks.lock().unwrap();
            let mut folders = self.folders.lock().unwrap();
            let used = items.iter().any(|b| b.category == trimmed)
                || folders.iter().any(|f| f == trimmed);
            if used {
                return Ok(folders.clone());
            }
            folders.push(trimmed.to_string());
            folders.sort();
        }
        self.persist_folders()?;
        Ok(self.list_folders())
    }

    pub fn remove_folder(&self, name: &str) -> Result<Vec<String>, String> {
        {
            let items = self.bookmarks.lock().unwrap();
            if items.iter().any(|b| b.category == name) {
                return Err("文件夹内仍有主机，不能直接删除".into());
            }
            let mut folders = self.folders.lock().unwrap();
            folders.retain(|f| f != name);
        }
        self.persist_folders()?;
        Ok(self.list_folders())
    }

    /// 级联删除文件夹：同事务删书签与密文，再移出空文件夹列表
    pub fn delete_folder_cascade(&self, name: &str) -> Result<(), String> {
        {
            let mut items = self.bookmarks.lock().unwrap();
            items.retain(|b| b.category != name);
            let mut folders = self.folders.lock().unwrap();
            folders.retain(|f| f != name);
        }
        self.persist_bookmarks()?;
        self.persist_folders()
    }

    pub fn settings(&self) -> Settings {
        self.settings.lock().unwrap().clone()
    }

    pub fn save_settings(&self, mut value: Settings) -> Result<Settings, String> {
        value.font_size = value.font_size.clamp(8, 40);
        value.ssh_ready_timeout = value.ssh_ready_timeout.clamp(1_000, 600_000);
        value.keepalive_interval = value.keepalive_interval.clamp(0, 600_000);
        value.keepalive_count = value.keepalive_count.clamp(1, 100);
        if !matches!(value.cursor_style.as_str(), "block" | "underline" | "bar") {
            value.cursor_style = default_cursor_style();
        }
        if !matches!(value.drag_drop.as_str(), "ask" | "overwrite" | "skip") {
            value.drag_drop = default_drag_drop();
        }
        value.scrollback = value.scrollback.clamp(100, 100_000);
        value.normalize_themes();
        *self.settings.lock().unwrap() = value.clone();
        write_json(&self.dir.join("settings.json"), &value)?;
        Ok(value)
    }

    // MARK: - 连接配置装配（跳板链 + 代理 + 认证）

    /// 按书签 id 装配 cfg_json：跳板递归展开、凭据解密、代理与保活覆盖
    pub fn connection_cfg_json(&self, id: &str) -> Result<String, String> {
        let bookmark = {
            let items = self.bookmarks.lock().unwrap();
            items
                .iter()
                .find(|b| b.id == id)
                .cloned()
                .ok_or_else(|| "书签不存在".to_string())?
        };
        let all = self.bookmarks.lock().unwrap().clone();
        let settings = self.settings.lock().unwrap().clone();

        let mut visited: HashSet<String> = HashSet::new();
        visited.insert(bookmark.id.clone());
        let mut hops: Vec<Value> = Vec::new();
        self.collect_hops(&bookmark.hops, &all, &mut visited, &mut hops)?;

        let auth = self.auth_json(&bookmark, "target")?;
        let proxy = if settings.global_proxy {
            let own = bookmark.proxy.trim();
            if !own.is_empty() {
                Some(own.to_string())
            } else if !settings.default_proxy.trim().is_empty() {
                Some(settings.default_proxy.trim().to_string())
            } else {
                None
            }
        } else {
            None
        };
        let keepalive_ms = bookmark
            .keepalive_interval
            .filter(|secs| *secs > 0)
            .map(|secs| u64::from(secs) * 1000)
            .unwrap_or(settings.keepalive_interval);

        let cfg = serde_json::json!({
            "kind": "ssh",
            "cols": 80,
            "rows": 24,
            "ssh_ready_timeout": settings.ssh_ready_timeout,
            "keepalive_interval_ms": keepalive_ms,
            "keepalive_count_max": settings.keepalive_count,
            "ssh": {
                "host": bookmark.host,
                "port": if bookmark.port == 0 { 22 } else { bookmark.port },
                "username": bookmark.username,
                "auth": auth,
                "term": settings.terminal_type,
                "hops": hops,
                "proxy": proxy,
            }
        });
        Ok(cfg.to_string())
    }

    /// 递归展开被引用书签自身的跳板（visited 防环；失效引用跳过并记日志）
    fn collect_hops(
        &self,
        ids: &[String],
        all: &[Bookmark],
        visited: &mut HashSet<String>,
        out: &mut Vec<Value>,
    ) -> Result<(), String> {
        for id in ids {
            if !visited.insert(id.clone()) {
                crate::logging::log(&format!("[Squall] 跳板引用成环，已跳过: {id}"));
                continue;
            }
            let Some(hop) = all.iter().find(|b| &b.id == id) else {
                crate::logging::log(&format!("[Squall] 跳板引用失效，已跳过: {id}"));
                continue;
            };
            // 被引用书签自身的跳板先展开（流量依次经过）
            self.collect_hops(&hop.hops, all, visited, out)?;
            out.push(serde_json::json!({
                "host": hop.host,
                "port": if hop.port == 0 { 22 } else { hop.port },
                "username": hop.username,
                "auth": self.auth_json(hop, "hop")?,
                "known_hosts_path": null,
            }));
        }
        Ok(())
    }

    /// 书签 → 核心认证形态（Password/Key/Agent）
    fn auth_json(&self, bookmark: &Bookmark, role: &str) -> Result<Value, String> {
        Ok(match bookmark.auth_kind.as_str() {
            "agent" => serde_json::json!("Agent"),
            "key" => {
                // 只向前端传递角色和固定标识，不暴露路径、凭据或系统错误详情。
                let content = read_private_key(
                    bookmark.key_path.as_deref().unwrap_or_default(),
                    squall_core::platform::home_dir,
                )
                .map_err(|reason| {
                    crate::err_text(squall_core::error::ScError::new(
                        squall_core::error::codes::LOCAL_IO,
                        format!("private_key:{role}:{reason}"),
                    ))
                })?;
                let passphrase = self.plain_secret(bookmark);
                let mut dict = serde_json::Map::new();
                dict.insert("private_key".into(), Value::String(content));
                if !passphrase.is_empty() {
                    dict.insert("passphrase".into(), Value::String(passphrase));
                }
                serde_json::json!({ "Key": dict })
            }
            _ => serde_json::json!({
                "Password": { "password": self.plain_secret(bookmark) }
            }),
        })
    }

    fn plain_secret(&self, bookmark: &Bookmark) -> String {
        bookmark
            .secret
            .as_ref()
            .and_then(|blob| squall_core::secret::decrypt(blob).ok())
            .map(|plain| plain.as_str().to_string())
            .unwrap_or_default()
    }
    // MARK: - 连接测试装配（严格跳板校验 + 凭据读取错误定位）

    /// 按测试请求装配 cfg_json：目标使用表单当前认证方式的值，跳板使用各自保存的凭据。
    /// 原始跳板先按当前递归路径严格校验，再按 Windows 正式连接顺序全局去重展开；
    /// 无效引用、成环、私钥读取和凭据解密失败都在拨号前返回诊断。
    pub fn test_ssh_cfg_json(
        &self,
        target: &Bookmark,
        target_credential: &str,
    ) -> Result<String, TestConfigError> {
        self.assemble_ssh_test(
            target,
            target_credential,
            &squall_core::platform::home_dir,
            &|blob| squall_core::secret::decrypt(blob).map(|plain| plain.as_str().to_string()),
        )
    }

    fn assemble_ssh_test(
        &self,
        target: &Bookmark,
        target_credential: &str,
        home_dir: &dyn Fn() -> Option<PathBuf>,
        decrypt: &dyn Fn(&str) -> Result<String, squall_core::error::ScError>,
    ) -> Result<String, TestConfigError> {
        use squall_core::error::codes;
        let all = self.bookmarks.lock().unwrap().clone();
        let settings = self.settings.lock().unwrap().clone();

        let target_host = target.host.trim().to_string();
        let target_port = if target.port == 0 { 22 } else { target.port };
        if target_host.is_empty() {
            return Err(TestConfigError {
                code: codes::INVALID_CONFIG,
                kind: "invalid_config",
                role: "target",
                hop_index: None,
                host: None,
                port: Some(target_port),
                auth_method: None,
                key_reason: None,
                detail: Some("主机不能为空"),
            });
        }

        // 1) 校验未过滤的原始跳板选择：空槽忽略，失效引用与回到当前递归路径的引用阻止拨号。
        let mut path: Vec<String> = Vec::new();
        if !target.id.trim().is_empty() {
            path.push(target.id.trim().to_string());
        }
        if let Err(problem) = validate_hop_selection(&target.hops, &all, &mut path, None) {
            return Err(hop_problem_error(&problem, &all, target));
        }

        // 2) 按 Windows 正常连接顺序展开：被引用书签自身跳板先行，全局集合去重。
        let mut visited: HashSet<String> = HashSet::new();
        let mut expanded: Vec<&Bookmark> = Vec::new();
        expand_test_hops(&target.hops, &all, &mut visited, &mut expanded);

        let target_auth = test_auth(
            target,
            Some(target_credential),
            "target",
            None,
            &target_host,
            target_port,
            home_dir,
            decrypt,
        )?;

        let mut hops = Vec::with_capacity(expanded.len());
        for (index, hop) in expanded.iter().enumerate() {
            let hop_index = (index + 1) as u32;
            let host = hop.host.trim().to_string();
            let port = if hop.port == 0 { 22 } else { hop.port };
            if host.is_empty() {
                return Err(TestConfigError {
                    code: codes::INVALID_CONFIG,
                    kind: "invalid_config",
                    role: "hop",
                    hop_index: Some(hop_index),
                    host: None,
                    port: Some(port),
                    auth_method: None,
                    key_reason: None,
                    detail: Some("主机不能为空"),
                });
            }
            let auth = test_auth(
                hop,
                None,
                "hop",
                Some(hop_index),
                &host,
                port,
                home_dir,
                decrypt,
            )?;
            hops.push(SshHop {
                host,
                port: Some(port),
                username: hop.username.clone(),
                auth,
                known_hosts_path: None,
            });
        }

        let proxy = if settings.global_proxy {
            let own = target.proxy.trim();
            if !own.is_empty() {
                Some(own.to_string())
            } else if !settings.default_proxy.trim().is_empty() {
                Some(settings.default_proxy.trim().to_string())
            } else {
                None
            }
        } else {
            None
        };
        let keepalive_ms = target
            .keepalive_interval
            .filter(|secs| *secs > 0)
            .map(|secs| u64::from(secs) * 1000)
            .unwrap_or(settings.keepalive_interval);
        // 直接序列化核心配置，避免逐层构造 JSON 时反复复制凭据。
        #[derive(Serialize)]
        struct TestConfig {
            kind: &'static str,
            cols: u16,
            rows: u16,
            ssh_ready_timeout: u64,
            keepalive_interval_ms: u64,
            keepalive_count_max: u32,
            ssh: SshConfig,
        }
        let cfg = TestConfig {
            kind: "ssh",
            cols: 80,
            rows: 24,
            ssh_ready_timeout: settings.ssh_ready_timeout,
            keepalive_interval_ms: keepalive_ms,
            keepalive_count_max: settings.keepalive_count,
            ssh: SshConfig {
                host: target_host,
                port: Some(target_port),
                username: target.username.trim().to_owned(),
                auth: target_auth,
                term: settings.terminal_type,
                hops,
                proxy,
                known_hosts_path: None,
            },
        };
        serde_json::to_string(&cfg).map_err(|_| TestConfigError {
            code: codes::INVALID_CONFIG,
            kind: "invalid_config",
            role: "target",
            hop_index: None,
            host: None,
            port: None,
            auth_method: None,
            key_reason: None,
            detail: Some("连接配置无效"),
        })
    }


    // MARK: - 导出 / 导入（与 macOS 方案 B 文件格式一致）

    pub fn export_bookmarks(&self) -> Result<(String, usize), String> {
        let items = self.bookmarks.lock().unwrap().clone();
        let mut arr: Vec<Value> = Vec::new();
        let mut undecryptable = 0usize;
        for b in &items {
            let secret = match b.secret.as_ref() {
                Some(blob) => match squall_core::secret::decrypt(blob) {
                    Ok(plain) => plain.as_str().to_string(),
                    Err(_) => {
                        if b.auth_kind != "agent" {
                            undecryptable += 1;
                        }
                        String::new()
                    }
                },
                None => String::new(),
            };
            let hops = if b.hops.is_empty() {
                String::new()
            } else {
                serde_json::to_string(&b.hops).unwrap_or_default()
            };
            arr.push(serde_json::json!({
                "id": b.id,
                "title": b.title,
                "host": b.host,
                "port": if b.port == 0 { 22 } else { b.port },
                "username": b.username,
                "authKind": b.auth_kind,
                "keyPath": b.key_path.clone().unwrap_or_default(),
                "category": b.category,
                "hops": hops,
                "proxy": b.proxy,
                "keepaliveInterval": b.keepalive_interval.unwrap_or(0),
                "createdAt": b.created_at,
                // 连接历史跨机携带（导入的「更新」分支保留本机值，见 import_bookmarks）
                "lastConnectedAt": b.last_connected_at,
                "tags": b.tags,
                "secret": secret,
            }));
        }
        // 顶层带全量文件夹（含空文件夹；导入端合并保真）
        let folders = self.list_folders();
        let json = serde_json::json!({ "version": 1, "bookmarks": arr, "folders": folders }).to_string();
        Ok((json, undecryptable))
    }

    /// 合并导入：判重键 host:port:user|authKind；id 撞车重映射并同步 hops
    pub fn import_bookmarks(&self, json_text: &str) -> Result<ImportOutcome, String> {
        let root: Value =
            serde_json::from_str(json_text).map_err(|err| format!("导出文件结构异常: {err}"))?;
        let items = root
            .get("bookmarks")
            .and_then(|value| value.as_array())
            .ok_or_else(|| "导出文件结构异常".to_string())?;

        let existing = self.bookmarks.lock().unwrap().clone();
        let existing_ids: HashSet<String> = existing.iter().map(|b| b.id.clone()).collect();
        let mut by_key: HashMap<String, Bookmark> = HashMap::new();
        for b in &existing {
            by_key.insert(
                format!(
                    "{}|{}",
                    norm_key(&b.host, b.port, &b.username),
                    b.auth_kind
                ),
                b.clone(),
            );
        }
        let mut used_ids: HashSet<String> = existing_ids.clone();

        let mut to_add: Vec<Bookmark> = Vec::new();
        let mut to_update: Vec<Bookmark> = Vec::new();
        let mut secrets: Vec<(String, String)> = Vec::new();
        let mut id_remap: HashMap<String, String> = HashMap::new();

        for item in items {
            let host = item_str(item, "host");
            let port = item
                .get("port")
                .and_then(|value| value.as_u64())
                .unwrap_or(22)
                .min(u64::from(u16::MAX)) as u16;
            let user = {
                let raw = item_str(item, "username");
                if raw.is_empty() {
                    std::env::var("USERNAME").unwrap_or_default()
                } else {
                    raw
                }
            };
            let auth_kind = {
                let raw = item_str(item, "authKind");
                if matches!(raw.as_str(), "password" | "key" | "agent") {
                    raw
                } else {
                    "password".to_string()
                }
            };
            let key = format!("{}|{}", norm_key(&host, port, &user), auth_kind);
            let id = item_str(item, "id");

            let secret = item_str(item, "secret");

            if let Some(existing_item) = by_key.get(&key) {
                // 更新分支：只覆盖白名单字段，连接历史沿用本机值（不读导入的 lastConnectedAt）
                let mut bm = existing_item.clone();
                let title = item_str(item, "title");
                if !title.is_empty() {
                    bm.title = title;
                }
                bm.key_path = non_empty(item_str(item, "keyPath"));
                bm.category = item_str(item, "category");
                bm.hops = parse_id_list(&item_str(item, "hops"));
                bm.tags = parse_tags(item);
                bm.proxy = item_str(item, "proxy");
                bm.keepalive_interval = item
                    .get("keepaliveInterval")
                    .and_then(|value| value.as_u64())
                    .filter(|secs| *secs > 0)
                    .map(|secs| secs.min(u64::from(u32::MAX)) as u32);
                if !secret.is_empty() {
                    secrets.push((bm.id.clone(), secret));
                }
                if !id.is_empty() {
                    id_remap.insert(id, bm.id.clone());
                }
                to_update.push(bm);
            } else {
                let mut bm = Bookmark {
                    id: if id.is_empty() { new_id() } else { id.clone() },
                    title: {
                        let title = item_str(item, "title");
                        if title.is_empty() {
                            host.clone()
                        } else {
                            title
                        }
                    },
                    host,
                    port,
                    username: user,
                    auth_kind,
                    key_path: non_empty(item_str(item, "keyPath")),
                    category: item_str(item, "category"),
                    tags: parse_tags(item),
                    hops: parse_id_list(&item_str(item, "hops")),
                    proxy: item_str(item, "proxy"),
                    keepalive_interval: item
                        .get("keepaliveInterval")
                        .and_then(|value| value.as_u64())
                        .filter(|secs| *secs > 0)
                        .map(|secs| secs.min(u64::from(u32::MAX)) as u32),
                    created_at: item
                        .get("createdAt")
                        .and_then(|value| value.as_f64())
                        .unwrap_or_else(now_secs),
                    // 新增条目还原导入值（旧文件无字段即 None，不报错）
                    last_connected_at: item.get("lastConnectedAt").and_then(|value| value.as_f64()),
                    secret: None,
                    has_password: false,
                };
                while used_ids.contains(&bm.id) {
                    bm.id = new_id();
                }
                if !id.is_empty() {
                    id_remap.insert(id, bm.id.clone());
                }
                used_ids.insert(bm.id.clone());
                if !secret.is_empty() {
                    secrets.push((bm.id.clone(), secret));
                }
                to_add.push(bm);
            }
        }

        // 新增与合并都已确定本机编号，此时按源引用顺序恢复跳板链。
        let mut dropped_hops = 0usize;
        let valid: HashSet<String> = existing_ids
            .iter()
            .cloned()
            .chain(to_add.iter().map(|b| b.id.clone()))
            .chain(to_update.iter().map(|b| b.id.clone()))
            .collect();
        for list in [&mut to_add, &mut to_update] {
            for bm in list.iter_mut() {
                let mut next: Vec<String> = Vec::new();
                for id in bm.hops.iter() {
                    let mapped = id_remap.get(id).cloned().unwrap_or_else(|| id.clone());
                    if mapped == bm.id || !valid.contains(&mapped) {
                        dropped_hops += 1;
                        continue;
                    }
                    if !next.contains(&mapped) {
                        next.push(mapped);
                    }
                }
                bm.hops = next;
            }
        }

        let added_count = to_add.len();
        let updated_count = to_update.len();
        {
            let mut items = self.bookmarks.lock().unwrap();
            for bm in to_update {
                if let Some(existing_item) = items.iter_mut().find(|b| b.id == bm.id) {
                    *existing_item = bm;
                }
            }
            for bm in to_add.iter() {
                items.push(bm.clone());
            }
        }
        for (id, plain) in secrets {
            if plain.is_empty() {
                continue;
            }
            if let Ok(blob) = squall_core::secret::encrypt(&plain) {
                let mut items = self.bookmarks.lock().unwrap();
                if let Some(item) = items.iter_mut().find(|b| b.id == id) {
                    item.secret = Some(blob);
                    item.has_password = true;
                }
            }
        }
        self.persist_bookmarks()?;


        // 顶层 folders 合并（含空文件夹保真；判重后追加并落盘）
        if let Some(list) = root.get("folders").and_then(|value| value.as_array()) {
            let mut folders = self.folders.lock().unwrap();
            let mut changed = false;
            for name in list.iter().filter_map(|value| value.as_str()) {
                let trimmed = name.trim();
                if !trimmed.is_empty() && !folders.iter().any(|f| f == trimmed) {
                    folders.push(trimmed.to_string());
                    changed = true;
                }
            }
            if changed {
                folders.sort();
                let snapshot = folders.clone();
                let _ = write_json(&self.dir.join("folders.json"), &snapshot);
            }
        }
        Ok(ImportOutcome {
            added: added_count,
            updated: updated_count,
            dropped_hops,
        })
    }

    fn persist_bookmarks(&self) -> Result<(), String> {
        let items = self.bookmarks.lock().unwrap().clone();
        write_json(&self.dir.join("bookmarks.json"), &items)
    }

    fn persist_folders(&self) -> Result<(), String> {
        let folders = self.folders.lock().unwrap().clone();
        write_json(&self.dir.join("folders.json"), &folders)
    }
}


#[derive(Debug, Clone, Copy, PartialEq)]
enum HopSelectionError {
    Missing,
    Cycle,
}

#[derive(Debug, Clone, PartialEq)]
struct HopProblem {
    kind: HopSelectionError,
    /// 包含问题引用的节点 id；`None` 表示目标自身的跳板选择。
    parent: Option<String>,
}

/// 严格校验原始跳板选择：空槽忽略，失效引用与回到当前递归路径的书签阻止拨号。
fn validate_hop_selection(
    ids: &[String],
    all: &[Bookmark],
    path: &mut Vec<String>,
    parent: Option<&str>,
) -> Result<(), HopProblem> {
    for raw in ids {
        let id = raw.trim();
        if id.is_empty() {
            continue;
        }
        if path.iter().any(|item| item == id) {
            return Err(HopProblem {
                kind: HopSelectionError::Cycle,
                parent: parent.map(str::to_string),
            });
        }
        let Some(hop) = all.iter().find(|bookmark| bookmark.id == id) else {
            return Err(HopProblem {
                kind: HopSelectionError::Missing,
                parent: parent.map(str::to_string),
            });
        };
        path.push(id.to_string());
        let result = validate_hop_selection(&hop.hops, all, path, Some(&hop.id));
        path.pop();
        result?;
    }
    Ok(())
}

/// Windows 正式连接顺序：被引用书签自身的跳板先展开，全局集合去重。
fn expand_test_hops<'a>(
    ids: &[String],
    all: &'a [Bookmark],
    visited: &mut HashSet<String>,
    out: &mut Vec<&'a Bookmark>,
) {
    for raw in ids {
        let id = raw.trim();
        if id.is_empty() {
            continue;
        }
        let Some(hop) = all.iter().find(|bookmark| bookmark.id == id) else {
            continue;
        };
        if !visited.insert(id.to_string()) {
            continue;
        }
        expand_test_hops(&hop.hops, all, visited, out);
        out.push(hop);
    }
}

/// 跳板校验失败定位到包含问题引用的节点，`hop_index` 取实际展开顺序。
fn hop_problem_error(problem: &HopProblem, all: &[Bookmark], target: &Bookmark) -> TestConfigError {
    use squall_core::error::codes;
    let mut visited: HashSet<String> = HashSet::new();
    let mut expanded: Vec<&Bookmark> = Vec::new();
    expand_test_hops(&target.hops, all, &mut visited, &mut expanded);
    let (role, hop_index, host, port) = match problem.parent.as_deref() {
        None => (
            "target",
            None,
            Some(target.host.trim().to_string()),
            Some(if target.port == 0 { 22 } else { target.port }),
        ),
        Some(parent_id) => {
            let index = expanded
                .iter()
                .position(|hop| hop.id == parent_id)
                .map(|position| (position + 1) as u32);
            let parent = all.iter().find(|bookmark| bookmark.id == parent_id);
            (
                "hop",
                index,
                parent.map(|bookmark| bookmark.host.trim().to_string()),
                parent.map(|bookmark| if bookmark.port == 0 { 22 } else { bookmark.port }),
            )
        }
    };
    TestConfigError {
        code: codes::INVALID_CONFIG,
        kind: "invalid_config",
        role,
        hop_index,
        host,
        port,
        auth_method: None,
        key_reason: None,
        detail: Some(match problem.kind {
            HopSelectionError::Missing => "跳板引用失效",
            HopSelectionError::Cycle => "跳板链引用成环",
        }),
    }
}

/// 单节点认证装配：目标用显式表单值，跳板用书签已存密文；Agent 不携带表单秘密。
#[allow(clippy::too_many_arguments)]
fn test_auth(
    bookmark: &Bookmark,
    explicit_credential: Option<&str>,
    role: &'static str,
    hop_index: Option<u32>,
    host: &str,
    port: u16,
    home_dir: &dyn Fn() -> Option<PathBuf>,
    decrypt: &dyn Fn(&str) -> Result<String, squall_core::error::ScError>,
) -> Result<SshAuth, TestConfigError> {
    use squall_core::error::codes;
    let auth_method = match bookmark.auth_kind.as_str() {
        "agent" => return Ok(SshAuth::Agent),
        "key" => "key",
        _ => "password",
    };
    let mut auth = if auth_method == "key" {
        SshAuth::Key {
            private_key: read_private_key(bookmark.key_path.as_deref().unwrap_or_default(), home_dir)
                .map_err(|reason| TestConfigError {
                    code: codes::LOCAL_IO,
                    kind: "key_read",
                    role,
                    hop_index,
                    host: Some(host.to_string()),
                    port: Some(port),
                    auth_method: Some("key"),
                    key_reason: Some(reason),
                    detail: Some("读取私钥失败"),
                })?,
            passphrase: None,
        }
    } else {
        SshAuth::Password { password: String::new() }
    };
    let credential = match explicit_credential {
        Some(value) => value.to_string(),
        None => match bookmark.secret.as_deref() {
            // 确认未保存：按无已存凭据处理，允许无需口令的私钥
            None => String::new(),
            Some(blob) => decrypt(blob).map_err(|err| TestConfigError {
                code: err.code,
                kind: "credential_read",
                role,
                hop_index,
                host: Some(host.to_string()),
                port: Some(port),
                auth_method: Some(auth_method),
                key_reason: None,
                detail: Some("读取本地凭据失败"),
            })?,
        },
    };
    match &mut auth {
        SshAuth::Key { passphrase, .. } if !credential.is_empty() => *passphrase = Some(credential),
        SshAuth::Password { password } => *password = credential,
        _ => {}
    }
    Ok(auth)
}

fn norm_key(host: &str, port: u16, user: &str) -> String {
    format!(
        "{}:{}:{}",
        host.trim().to_lowercase(),
        if port == 0 { 22 } else { port },
        user.trim()
    )
}

fn item_str(item: &Value, key: &str) -> String {
    item.get(key)
        .and_then(|value| value.as_str())
        .unwrap_or("")
        .to_string()
}

fn non_empty(value: String) -> Option<String> {
    if value.is_empty() {
        None
    } else {
        Some(value)
    }
}

fn parse_id_list(raw: &str) -> Vec<String> {
    if raw.is_empty() {
        return Vec::new();
    }
    serde_json::from_str::<Vec<String>>(raw).unwrap_or_default()
}

/// 导入条目 tags 解析（缺省空表；旧格式文件兼容）
fn parse_tags(item: &serde_json::Value) -> Vec<String> {
    item.get("tags")
        .and_then(|value| value.as_array())
        .map(|list| {
            list.iter()
                .filter_map(|value| value.as_str().map(String::from))
                .collect()
        })
        .unwrap_or_default()
}

fn normalize_folders(folders: Vec<String>) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    for name in folders {
        let trimmed = name.trim().to_string();
        if trimmed.is_empty() || out.contains(&trimmed) {
            continue;
        }
        out.push(trimmed);
    }
    out.sort();
    out
}

fn private_key_read_error(error: std::io::Error) -> &'static str {
    match error.kind() {
        std::io::ErrorKind::NotFound => "notFound",
        std::io::ErrorKind::PermissionDenied => "permission",
        std::io::ErrorKind::IsADirectory => "directory",
        _ => "unreadable",
    }
}

fn read_private_key(
    path: &str,
    home_dir: impl FnOnce() -> Option<PathBuf>,
) -> Result<String, &'static str> {
    let raw = path.trim();
    if raw.is_empty() {
        return Err("empty");
    }
    let path = if raw == "~" {
        home_dir().ok_or("unreadable")?
    } else if let Some(rest) = raw.strip_prefix("~/").or_else(|| raw.strip_prefix("~\\")) {
        home_dir().ok_or("unreadable")?.join(rest)
    } else {
        PathBuf::from(raw)
    };
    // Windows 直接读取目录会报拒绝访问，先区分目录和普通文件。
    let metadata = fs::metadata(&path).map_err(private_key_read_error)?;
    if metadata.is_dir() {
        return Err("directory");
    }
    if !metadata.is_file() {
        return Err("unreadable");
    }
    fs::read_to_string(path).map_err(private_key_read_error)
}

fn init_secret(dir: &Path) -> bool {
    if fs::create_dir_all(dir).is_err() {
        return false;
    }
    let salt_path = dir.join("secret_salt");
    let salt = fs::read_to_string(&salt_path)
        .ok()
        .map(|text| text.trim().to_string())
        .filter(|text| !text.is_empty())
        .unwrap_or_else(|| {
            let fresh = squall_core::secret::gen_salt().unwrap_or_default();
            let _ = fs::write(&salt_path, &fresh);
            fresh
        });
    if salt.is_empty() {
        return false;
    }
    let cfg = serde_json::json!({
        "salt_b64": salt,
        "device_dir": dir.to_string_lossy(),
    })
    .to_string();
    squall_core::secret::init(&cfg).is_ok()
}

pub(crate) fn data_dir() -> PathBuf {
    #[cfg(windows)]
    {
        if let Ok(base) = std::env::var("LOCALAPPDATA") {
            return PathBuf::from(base).join("Squall");
        }
    }
    squall_core::platform::home_dir()
        .unwrap_or_else(|| PathBuf::from("."))
        .join(".squall")
}

fn load_json<T: for<'de> Deserialize<'de>>(path: &Path) -> Option<T> {
    let text = fs::read_to_string(path).ok()?;
    serde_json::from_str(&text).ok()
}

fn write_json<T: Serialize>(path: &Path, value: &T) -> Result<(), String> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).map_err(|e| format!("创建数据目录失败: {e}"))?;
    }
    let text = serde_json::to_string_pretty(value).map_err(|e| format!("序列化失败: {e}"))?;
    fs::write(path, text).map_err(|e| format!("写入 {} 失败: {e}", path.display()))
}

fn new_id() -> String {
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    format!("{}-{}", std::process::id(), nanos)
}

fn now_secs() -> f64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs_f64())
        .unwrap_or(0.0)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// 测试用临时数据目录：落在 target/ 下，用后删除（不污染用户数据目录）
    fn temp_store(tag: &str) -> Store {
        let dir = std::env::current_dir()
            .unwrap()
            .join("target")
            .join("store-tests")
            .join(format!("{tag}-{}", new_id()));
        let _ = fs::create_dir_all(&dir);
        Store::open(dir)
    }

    fn cleanup(store: &Store) {
        let _ = fs::remove_dir_all(&store.dir);
    }

    #[test]
    fn 工作区字段往返与损坏保护() {
        use super::workspace::Workspace;
        let store = test_store("workspace");
        let data = serde_json::json!({
            "name": "测试", "version": 1, "selectedTab": 0,
            "tabs": [{"title": "终端", "focusedPane": 1,
                "split": {"kind":"split", "axis":"horizontal", "ratio":0.4,
                    "top":{"kind":"pane", "index":0}, "bottom":{"kind":"pane", "index":1}},
                "panes":[{"kind":"local"}, {"kind":"bookmark", "bookmarkId":"1"}]}]
        });
        let item = || serde_json::from_value::<Workspace>(data.clone()).unwrap();
        assert!(store.list_workspaces().unwrap().is_empty());
        store.save_workspace(item(), false).unwrap();
        assert!(store.save_workspace(item(), false).is_err());
        store.save_workspace(item(), true).unwrap();
        assert_eq!(serde_json::to_value(&store.list_workspaces().unwrap()[0]).unwrap(), data);
        let mut bad = data.clone();
        bad["tabs"][0]["split"]["bottom"]["index"] = 0.into();
        assert!(store.save_workspace(serde_json::from_value(bad).unwrap(), true).is_err());
        let mut extra = data.clone();
        extra["tabs"][0]["panes"][0]["password"] = "".into();
        assert!(serde_json::from_value::<Workspace>(extra).is_err());
        assert!(store.delete_workspace("测试").unwrap().is_empty());
        let path = store.dir.join("workspaces.json");
        fs::write(&path, "[").unwrap();
        assert!(store.save_workspace(item(), false).is_err());
        assert_eq!(fs::read_to_string(path).unwrap(), "[");
        cleanup(&store);
    }

    #[test]
    fn 主题兼容旧配置并按字段回退() {
        let store = temp_store("theme");
        let path = store.dir.join("settings.json");
        assert_eq!(store.settings().theme, "system");
        for mode in ["dark", "light", "system"] {
            write_json(&path, &serde_json::json!({"theme": mode, "fontSize": 18})).unwrap();
            let reopened = Store::open(store.dir.clone());
            let mut settings = reopened.settings();
            assert_eq!(settings.theme, mode);
            assert!(settings.keepalive_migrated);
            assert_eq!(settings.font_size, 18);
            let json = serde_json::to_value(&settings).unwrap();
            assert_eq!(json["lightTerminalTheme"], "paperLight");
            assert_eq!(json["darkTerminalTheme"], "amberDark");
            settings.light_terminal_theme = "amberDark".into();
            settings.dark_terminal_theme = "paperLight".into();
            reopened.save_settings(settings).unwrap();
            let saved = Store::open(store.dir.clone()).settings();
            assert_eq!(saved.theme, mode);
            assert_eq!(saved.light_terminal_theme, "amberDark");
            assert_eq!(saved.dark_terminal_theme, "paperLight");
        }
        write_json(&path, &serde_json::json!({"fontSize": 18})).unwrap();
        let missing = Store::open(store.dir.clone()).settings();
        assert_eq!(missing.theme, "system");
        assert_eq!(missing.font_size, 18);
        let mut invalid = store.settings();
        invalid.theme = "unknown".into();
        invalid.dark_terminal_theme = "unknown".into();
        invalid.light_terminal_theme = "amberDark".into();
        let saved = store.save_settings(invalid).unwrap();
        assert_eq!(saved.theme, "system");
        assert_eq!(saved.dark_terminal_theme, "amberDark");
        assert_eq!(saved.light_terminal_theme, "amberDark");
        cleanup(&store);
    }

    fn sample_bookmark(host: &str) -> Bookmark {
        Bookmark {
            id: new_id(),
            title: host.to_string(),
            host: host.to_string(),
            port: 22,
            username: "root".into(),
            auth_kind: "password".into(),
            key_path: None,
            category: String::new(),
            tags: Vec::new(),
            hops: Vec::new(),
            proxy: String::new(),
            keepalive_interval: None,
            created_at: 100.0,
            last_connected_at: None,
            secret: None,
            has_password: false,
        }
    }

    fn key_test_dir() -> PathBuf {
        let dir = Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../agent_scripts/tmp")
            .join(format!("windows-private-key-{}", new_id()));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn private_key_home_and_read_errors() {
        let dir = key_test_dir();
        let home = || Some(dir.clone());
        let file = dir.join("fixture");
        fs::write(&file, "sample").unwrap();
        for path in ["~/fixture", r"~\fixture", file.to_str().unwrap()] {
            assert_eq!(read_private_key(path, home).unwrap(), "sample");
        }
        for path in ["~", "~/", r"~\", dir.to_str().unwrap()] {
            assert_eq!(read_private_key(path, home).unwrap_err(), "directory");
        }
        assert_eq!(read_private_key("  ", home).unwrap_err(), "empty");
        assert_eq!(read_private_key("~/missing", home).unwrap_err(), "notFound");
        assert_eq!(read_private_key("~/fixture", || None).unwrap_err(), "unreadable");
        fs::write(&file, [0xff]).unwrap();
        assert_eq!(read_private_key("~/fixture", home).unwrap_err(), "unreadable");
        // 权限随运行账号而异，直接验证系统拒绝访问时的分类。
        let denied = std::io::ErrorKind::PermissionDenied;
        assert_eq!(private_key_read_error(denied.into()), "permission");
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn private_key_target_and_nested_hop_fail_before_session_creation() {
        let dir = key_test_dir();
        // 让凭据模块使用测试标识，避免查询当前设备的系统标识。
        fs::write(dir.join("device-id"), "fixture-device").unwrap();
        let store = Store::open(dir);
        let mut jump = sample_bookmark("inner");
        jump.auth_kind = "key".into();
        store.save_bookmark(jump.clone(), None).unwrap();
        assert_eq!(store.connection_cfg_json(&jump.id).unwrap_err(), "6002: private_key:target:empty");

        let mut outer = sample_bookmark("outer");
        outer.auth_kind = "agent".into();
        outer.hops.push(jump.id.clone());
        store.save_bookmark(outer.clone(), None).unwrap();
        let mut target = sample_bookmark("target");
        target.hops.push(outer.id);
        store.save_bookmark(target.clone(), None).unwrap();
        assert_eq!(store.connection_cfg_json(&target.id).unwrap_err(), "6002: private_key:hop:empty");

        let file = store.dir.join("fixture");
        fs::write(&file, "sample").unwrap();
        jump.key_path = Some(file.to_str().unwrap().into());
        store.save_bookmark(jump.clone(), None).unwrap();
        let cfg: Value = serde_json::from_str(&store.connection_cfg_json(&target.id).unwrap()).unwrap();
        let ssh = &cfg["ssh"];
        assert_eq!(ssh["hops"][0]["auth"], serde_json::json!({"Key": {"private_key": "sample"}}));
        assert_eq!(ssh["hops"][1]["auth"], "Agent");
        assert_eq!(ssh["auth"], serde_json::json!({"Password": {"password": ""}}));

        // 重连重新装配配置，跳板和直接连接都必须报告文件已丢失。
        fs::remove_file(file).unwrap();
        assert_eq!(store.connection_cfg_json(&target.id).unwrap_err(), "6002: private_key:hop:notFound");
        assert_eq!(store.connection_cfg_json(&jump.id).unwrap_err(), "6002: private_key:target:notFound");
        cleanup(&store);
    }

    /// 旧 bookmarks.json 无 lastConnectedAt 字段时解析为 None（跨版本容错）
    #[test]
    fn 书签旧数据缺连接时间为空() {
        let json = r#"{"id":"a","title":"t","host":"h","port":22,"username":"u","createdAt":1.0}"#;
        let item: Bookmark = serde_json::from_str(json).unwrap();
        assert!(item.last_connected_at.is_none());
    }

    /// mark_connected 就地回填并落盘，重开可见
    #[test]
    fn 连接成功回填连接时间并落盘() {
        let store = temp_store("mark");
        let item = sample_bookmark("10.0.0.1");
        let id = item.id.clone();
        store.save_bookmark(item, None).unwrap();
        store.mark_connected(&id).unwrap();
        let reloaded = Store::open(store.dir.clone());
        let found = reloaded
            .list_bookmarks()
            .into_iter()
            .find(|b| b.id == id)
            .unwrap();
        assert!(found.last_connected_at.unwrap() > 0.0);
        cleanup(&store);
    }

    /// 编辑保存书签不清空既有连接历史（前端草稿不参与该字段）
    #[test]
    fn 编辑保存保留连接历史() {
        let store = temp_store("save");
        let item = sample_bookmark("10.0.0.2");
        let id = item.id.clone();
        store.save_bookmark(item, None).unwrap();
        store.mark_connected(&id).unwrap();
        let mut draft = store
            .list_bookmarks()
            .into_iter()
            .find(|b| b.id == id)
            .unwrap();
        draft.title = "改名".into();
        draft.last_connected_at = None;
        store.save_bookmark(draft, None).unwrap();
        let found = store
            .list_bookmarks()
            .into_iter()
            .find(|b| b.id == id)
            .unwrap();
        assert!(found.last_connected_at.unwrap() > 0.0);
        cleanup(&store);
    }

    /// 导入：新增条目还原 lastConnectedAt；更新条目保本机值；旧文件缺字段不报错
    #[test]
    fn 导入新增还原更新保本机() {
        let store = temp_store("import");
        let local = sample_bookmark("10.0.0.3");
        let local_id = local.id.clone();
        store.save_bookmark(local, None).unwrap();
        store.mark_connected(&local_id).unwrap();
        let local_ms = store
            .list_bookmarks()
            .into_iter()
            .find(|b| b.id == local_id)
            .unwrap()
            .last_connected_at
            .unwrap();

        // 同 key 更新（导入值 9000 不应覆盖本机值）+ 新 key 新增（导入值 5000 还原）
        let json = r#"{
            "version": 1,
            "bookmarks": [
                {"id":"other","title":"同机","host":"10.0.0.3","port":22,"username":"root","authKind":"password","lastConnectedAt":9000.0},
                {"id":"fresh","title":"新机","host":"10.0.0.9","port":22,"username":"root","authKind":"password","lastConnectedAt":5000.0},
                {"id":"legacy","title":"旧机","host":"10.0.0.8","port":22,"username":"root","authKind":"password"}
            ],
            "folders": []
        }"#;
        let outcome = store.import_bookmarks(json).unwrap();
        assert_eq!(outcome.added, 2);
        assert_eq!(outcome.updated, 1);
        let items = store.list_bookmarks();
        let kept = items.iter().find(|b| b.host == "10.0.0.3").unwrap();
        assert_eq!(kept.last_connected_at, Some(local_ms));
        let fresh = items.iter().find(|b| b.host == "10.0.0.9").unwrap();
        assert_eq!(fresh.last_connected_at, Some(5000.0));
        let legacy = items.iter().find(|b| b.host == "10.0.0.8").unwrap();
        assert!(legacy.last_connected_at.is_none());
        cleanup(&store);
    }

    #[test]
    fn 导入混合编号前向引用与合并跳板() {
        let store = temp_store("import-hops");
        let local = sample_bookmark("jump");
        let id = local.id.clone();
        store.save_bookmark(local, None).unwrap();
        store.save_bookmark(sample_bookmark("updated"), None).unwrap();
        let uuid = "6BF8B778-F3FC-4149-B876-39C8E65941D3";
        let hops = serde_json::json!(["source-jump", uuid, id]).to_string();
        let input = serde_json::json!({"bookmarks": [
            {"id":"target", "host":"target", "username":"root", "hops":hops},
            {"id":"old", "host":"updated", "username":"root", "hops":hops},
            {"id":"source-jump", "host":"jump", "username":"root"},
            {"id":uuid, "host":"second", "username":"root"},
            {"id":id, "host":"third", "username":"root"},
            {"id":"empty", "host":"", "username":"root"}
        ]});
        let outcome = store.import_bookmarks(&input.to_string()).unwrap();
        assert_eq!((outcome.added, outcome.updated, outcome.dropped_hops), (4, 2, 0));
        let items = store.list_bookmarks();
        assert!(items.iter().any(|b| b.host.is_empty()));
        let third = &items.iter().find(|b| b.host == "third").unwrap().id;
        assert_ne!(third, &id);
        for host in ["target", "updated"] {
            let b = items.iter().find(|b| b.host == host).unwrap();
            assert_eq!(b.hops, [id.as_str(), uuid, third.as_str()]);
            let cfg: Value = serde_json::from_str(&store.connection_cfg_json(&b.id).unwrap()).unwrap();
            let chain = cfg["ssh"]["hops"].as_array().unwrap();
            let hosts: Vec<_> = chain.iter().map(|hop| hop["host"].as_str().unwrap()).collect();
            assert_eq!(hosts, ["jump", "second", "third"]);
        }
        let (json, _) = store.export_bookmarks().unwrap();
        let copy = temp_store("import-hops-copy");
        assert_eq!(copy.import_bookmarks(&json).unwrap().dropped_hops, 0);
        let target = copy.list_bookmarks().into_iter().find(|b| b.host == "target").unwrap();
        assert_eq!(target.hops, [id.as_str(), uuid, third.as_str()]);
        cleanup(&copy);
        cleanup(&store);
    }
    /// 快速命令：增删改与文件夹删除回根级（不级联删命令）
    #[test]
    fn 快速命令增删与删除文件夹回根级() {
        let store = temp_store("quick");
        let data = store
            .save_quick_folder(QuickCommandFolder {
                id: String::new(),
                name: "运维".into(),
            })
            .unwrap();
        let folder_id = data.folders[0].id.clone();

        let data = store
            .save_quick_command(QuickCommand {
                id: String::new(),
                name: "磁盘".into(),
                command: "df -h".into(),
                folder_id: Some(folder_id.clone()),
                append_nl: true,
            })
            .unwrap();
        let cmd_id = data.commands[0].id.clone();
        assert_eq!(data.commands[0].folder_id.as_deref(), Some(folder_id.as_str()));

        // 改名不动归属
        let data = store
            .save_quick_folder(QuickCommandFolder {
                id: folder_id.clone(),
                name: "运维巡检".into(),
            })
            .unwrap();
        assert_eq!(data.folders[0].name, "运维巡检");
        assert_eq!(data.commands[0].folder_id.as_deref(), Some(folder_id.as_str()));

        // 删除文件夹：命令保留并回根级
        let data = store.delete_quick_folder(&folder_id).unwrap();
        assert!(data.folders.is_empty());
        assert_eq!(data.commands.len(), 1);
        assert!(data.commands[0].folder_id.is_none());

        // 删除命令
        let data = store.delete_quick_command(&cmd_id).unwrap();
        assert!(data.commands.is_empty());

        // 落盘可重开
        let reloaded = Store::open(store.dir.clone());
        assert!(reloaded.list_quick().commands.is_empty());
        cleanup(&store);
    }

    /// 契约边界：appendNL 键名必须与前端逐字一致（rename_all 会把 append_nl 折叠成 appendNl）
    #[test]
    fn 快速命令键名与前端一致() {
        let data = QuickData {
            commands: vec![QuickCommand {
                id: "c1".into(),
                name: "磁盘".into(),
                command: "df -h".into(),
                folder_id: None,
                append_nl: false,
            }],
            folders: vec![QuickCommandFolder {
                id: "f1".into(),
                name: "运维".into(),
            }],
        };
        let value = serde_json::to_value(&data).unwrap();
        let cmd = &value["commands"][0];
        assert!(cmd.get("appendNL").is_some(), "缺少 appendNL 键: {cmd}");
        assert!(cmd.get("appendNl").is_none(), "不应出现 appendNl: {cmd}");
        assert!(cmd.get("folderId").is_some());
        // 前端 false 必须真正被反序列化（否则恒取默认 true）
        let parsed: QuickCommand =
            serde_json::from_str(r#"{"id":"c1","name":"n","command":"c","folderId":null,"appendNL":false}"#)
                .unwrap();
        assert!(!parsed.append_nl);
    }

    /// 命令编辑：同 id 保存是更新而非追加（不对命令数造成变化）
    #[test]
    fn 快速命令同id保存为更新() {
        let store = temp_store("quick-update");
        let data = store
            .save_quick_command(QuickCommand {
                id: String::new(),
                name: "旧名".into(),
                command: "old".into(),
                folder_id: None,
                append_nl: true,
            })
            .unwrap();
        let id = data.commands[0].id.clone();
        let data = store
            .save_quick_command(QuickCommand {
                id: id.clone(),
                name: "新名".into(),
                command: "new".into(),
                folder_id: None,
                append_nl: false,
            })
            .unwrap();
        assert_eq!(data.commands.len(), 1);
        assert_eq!(data.commands[0].name, "新名");
        assert!(!data.commands[0].append_nl);
        cleanup(&store);
    }

    /// 测试用隔离存储：预置 device-id，避免读取真实机器标识。
    fn test_store(tag: &str) -> Store {
        let dir = std::env::current_dir()
            .unwrap()
            .join("target")
            .join("store-tests")
            .join(format!("{tag}-{}", new_id()));
        let _ = fs::create_dir_all(&dir);
        fs::write(dir.join("device-id"), "fixture-device").unwrap();
        Store::open(dir)
    }

    /// 绕过保存过滤直接写入存储，用于构造循环与失效引用。
    fn put_raw(store: &Store, bookmark: Bookmark) {
        store.bookmarks.lock().unwrap().push(bookmark);
    }

    fn draft_target(host: &str) -> Bookmark {
        let mut bookmark = sample_bookmark(host);
        bookmark.id = String::new();
        bookmark
    }

    fn stored_secret(store: &Store, id: &str) -> Option<String> {
        store
            .bookmarks
            .lock()
            .unwrap()
            .iter()
            .find(|b| b.id == id)
            .and_then(|b| b.secret.clone())
    }

    #[test]
    fn 保存复核认证方式禁止跨方式继承密文() {
        let store = test_store("auth-switch");
        let mut item = sample_bookmark("10.0.0.10");
        item.auth_kind = "password".into();
        let saved = store.save_bookmark(item, Some("pw-secret".into())).unwrap();
        let id = saved.id.clone();
        assert!(saved.secret.is_none());
        assert!(stored_secret(&store, &id).is_some());

        // 同方式且未提交新值：保留原密文
        let mut draft = store
            .list_bookmarks()
            .into_iter()
            .find(|b| b.id == id)
            .unwrap();
        store.save_bookmark(draft.clone(), None).unwrap();
        let kept = stored_secret(&store, &id);
        assert!(kept.is_some());

        // 切到私钥且传 None：禁止继承密码密文
        draft.auth_kind = "key".into();
        draft.key_path = Some("~/id_ed25519".into());
        store.save_bookmark(draft.clone(), None).unwrap();
        assert!(stored_secret(&store, &id).is_none());

        // 私钥口令写入、保留与清空
        store
            .save_bookmark(draft.clone(), Some("pass-secret".into()))
            .unwrap();
        let key_secret = stored_secret(&store, &id);
        assert!(key_secret.is_some());
        store.save_bookmark(draft.clone(), None).unwrap();
        assert_eq!(stored_secret(&store, &id), key_secret);

        // 切到 Agent：即使传入值也清除
        let mut agent = draft.clone();
        agent.auth_kind = "agent".into();
        store
            .save_bookmark(agent.clone(), Some("ignored".into()))
            .unwrap();
        assert!(stored_secret(&store, &id).is_none());

        // 切回密码且传 None：没有同方式原值，保持未保存
        let mut back = agent.clone();
        back.auth_kind = "password".into();
        store.save_bookmark(back.clone(), None).unwrap();
        assert!(stored_secret(&store, &id).is_none());

        // 显式写入新值，空串清除
        store
            .save_bookmark(back.clone(), Some("new-pw".into()))
            .unwrap();
        assert!(stored_secret(&store, &id).is_some());
        store.save_bookmark(back, Some(String::new())).unwrap();
        assert!(stored_secret(&store, &id).is_none());
        cleanup(&store);
    }

    #[test]
    fn 读取目标凭据区分未保存与读取失败() {
        let store = test_store("credential-read");
        let plain = sample_bookmark("10.0.0.11");
        let id = plain.id.clone();
        store.save_bookmark(plain, None).unwrap();
        // 确认未保存返回空串而不是拒绝
        assert_eq!(store.bookmark_password(&id).unwrap(), "");

        let mut agent = sample_bookmark("10.0.0.12");
        agent.auth_kind = "agent".into();
        let agent_id = agent.id.clone();
        store.save_bookmark(agent, None).unwrap();
        assert_eq!(store.bookmark_password(&agent_id).unwrap(), "");

        // 密文损坏时以带本地错误码的拒绝返回
        store
            .bookmarks
            .lock()
            .unwrap()
            .iter_mut()
            .find(|b| b.id == id)
            .unwrap()
            .secret = Some("AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA==".into());
        let err = store.bookmark_password(&id).unwrap_err();
        assert_eq!(err.code, squall_core::error::codes::SECRET_DECRYPT_FAILED);

        assert_eq!(
            store.bookmark_password("missing-id").unwrap_err().code,
            squall_core::error::codes::INVALID_ARG
        );
        cleanup(&store);
    }

    #[test]
    fn 测试装配严格校验原始跳板并按正式顺序展开() {
        let store = test_store("test-hops");
        let mut a = sample_bookmark("hop-a");
        a.id = "hop-a".into();
        a.auth_kind = "agent".into();
        store.save_bookmark(a.clone(), None).unwrap();
        let mut b = sample_bookmark("hop-b");
        b.id = "hop-b".into();
        b.auth_kind = "agent".into();
        b.hops = vec![a.id.clone()];
        store.save_bookmark(b.clone(), None).unwrap();
        let mut c = sample_bookmark("hop-c");
        c.id = "hop-c".into();
        c.auth_kind = "agent".into();
        c.hops = vec![a.id.clone()];
        store.save_bookmark(c.clone(), None).unwrap();

        let dir = store.dir.clone();
        let home = || Some(dir.clone());
        let no_decrypt = |_blob: &str| -> Result<String, squall_core::error::ScError> {
            panic!("目标与 Agent 跳板不应读取已存密文")
        };

        // 不同分支共用跳板：Windows 全局去重，按被引用书签自身跳板先行展开
        let mut target = draft_target("target.example");
        target.hops = vec![b.id.clone(), c.id.clone()];
        let cfg: Value = serde_json::from_str(
            &store
                .assemble_ssh_test(&target, "", &home, &no_decrypt)
                .unwrap(),
        )
        .unwrap();
        let hosts: Vec<_> = cfg["ssh"]["hops"]
            .as_array()
            .unwrap()
            .iter()
            .map(|hop| hop["host"].as_str().unwrap())
            .collect();
        assert_eq!(hosts, ["hop-a", "hop-b", "hop-c"]);

        // 同层重复与空槽：空槽忽略，重复项按全局去重只保留一次
        let mut duplicated = draft_target("target.example");
        duplicated.hops = vec![String::new(), a.id.clone(), "  ".into(), a.id.clone()];
        let cfg: Value = serde_json::from_str(
            &store
                .assemble_ssh_test(&duplicated, "", &home, &no_decrypt)
                .unwrap(),
        )
        .unwrap();
        let hosts: Vec<_> = cfg["ssh"]["hops"]
            .as_array()
            .unwrap()
            .iter()
            .map(|hop| hop["host"].as_str().unwrap())
            .collect();
        assert_eq!(hosts, ["hop-a"]);

        // 失效引用：目标自身的选择指出目标节点
        let mut broken = draft_target("target.example");
        broken.hops = vec![a.id.clone(), "ghost".into()];
        let err = store
            .assemble_ssh_test(&broken, "", &home, &no_decrypt)
            .unwrap_err();
        assert_eq!(err.code, squall_core::error::codes::INVALID_CONFIG);
        assert_eq!(err.kind, "invalid_config");
        assert_eq!(err.role, "target");
        assert_eq!(err.hop_index, None);
        assert_eq!(err.host.as_deref(), Some("target.example"));
        assert_eq!(err.detail, Some("跳板引用失效"));

        // 嵌套失效引用：指出包含问题引用的跳板
        let mut inner_missing = sample_bookmark("hop-broken");
        inner_missing.id = "hop-broken".into();
        inner_missing.auth_kind = "agent".into();
        inner_missing.hops = vec!["ghost".into()];
        put_raw(&store, inner_missing);
        let mut nested = draft_target("target.example");
        nested.hops = vec!["hop-broken".into()];
        let err = store
            .assemble_ssh_test(&nested, "", &home, &no_decrypt)
            .unwrap_err();
        assert_eq!(err.kind, "invalid_config");
        assert_eq!(err.role, "hop");
        assert_eq!(err.hop_index, Some(1));
        assert_eq!(err.host.as_deref(), Some("hop-broken"));
        assert_eq!(err.detail, Some("跳板引用失效"));

        // 真实循环 B↔C：即使全局去重会掩盖，也必须在测试拨号前阻止
        let mut cyc1 = sample_bookmark("cycle-1");
        cyc1.id = "cycle-1".into();
        cyc1.auth_kind = "agent".into();
        cyc1.hops = vec!["cycle-2".into()];
        let mut cyc2 = sample_bookmark("cycle-2");
        cyc2.id = "cycle-2".into();
        cyc2.auth_kind = "agent".into();
        cyc2.hops = vec!["cycle-1".into()];
        put_raw(&store, cyc1);
        put_raw(&store, cyc2);
        let mut cyclic = draft_target("target.example");
        cyclic.hops = vec!["cycle-1".into()];
        let err = store
            .assemble_ssh_test(&cyclic, "", &home, &no_decrypt)
            .unwrap_err();
        assert_eq!(err.code, squall_core::error::codes::INVALID_CONFIG);
        assert_eq!(err.kind, "invalid_config");
        assert_eq!(err.role, "hop");
        // 展开顺序为 cycle-2、cycle-1；指出被回到路径的引用所在节点 cycle-2
        assert_eq!(err.hop_index, Some(1));
        assert_eq!(err.host.as_deref(), Some("cycle-2"));
        assert_eq!(err.detail, Some("跳板链引用成环"));

        // 目标自身回环：当前递归路径从目标开始
        let mut self_cycle = sample_bookmark("self");
        self_cycle.id = "self-target".into();
        self_cycle.auth_kind = "agent".into();
        self_cycle.hops = vec!["self-target".into()];
        let err = store
            .assemble_ssh_test(&self_cycle, "", &home, &no_decrypt)
            .unwrap_err();
        assert_eq!(err.role, "target");
        assert_eq!(err.host.as_deref(), Some("self"));
        assert_eq!(err.detail, Some("跳板链引用成环"));
        cleanup(&store);
    }

    #[test]
    fn 测试装配目标使用当前表单值不回退已存凭据() {
        let store = test_store("test-target-cred");
        let dir = key_test_dir();
        let key_file = dir.join("id_test");
        fs::write(&key_file, "KEYDATA").unwrap();
        let home = || Some(dir.clone());
        let no_decrypt = |_blob: &str| -> Result<String, squall_core::error::ScError> {
            panic!("目标凭据不应读取已存密文")
        };
        let mut target = sample_bookmark("10.0.0.20");
        target.id = "existing-target".into();
        target.auth_kind = "password".into();
        target.secret = Some("stale-ciphertext".into());

        // 主动清空不回退到旧密码，口令首尾空白保留
        let cfg: Value = serde_json::from_str(
            &store
                .assemble_ssh_test(&target, "", &home, &no_decrypt)
                .unwrap(),
        )
        .unwrap();
        assert_eq!(cfg["ssh"]["auth"], serde_json::json!({"Password": {"password": ""}}));
        let cfg: Value = serde_json::from_str(
            &store
                .assemble_ssh_test(&target, "  new-pw  ", &home, &no_decrypt)
                .unwrap(),
        )
        .unwrap();
        assert_eq!(
            cfg["ssh"]["auth"],
            serde_json::json!({"Password": {"password": "  new-pw  "}})
        );

        // 私钥：无口令不携带 passphrase，非空口令保留空白
        let mut key_target = target.clone();
        key_target.auth_kind = "key".into();
        key_target.key_path = Some("~/id_test".into());
        let cfg: Value = serde_json::from_str(
            &store
                .assemble_ssh_test(&key_target, "", &home, &no_decrypt)
                .unwrap(),
        )
        .unwrap();
        assert_eq!(
            cfg["ssh"]["auth"],
            serde_json::json!({"Key": {"private_key": "KEYDATA"}})
        );
        let cfg: Value = serde_json::from_str(
            &store
                .assemble_ssh_test(&key_target, "  pp  ", &home, &no_decrypt)
                .unwrap(),
        )
        .unwrap();
        assert_eq!(cfg["ssh"]["auth"]["Key"]["passphrase"], "  pp  ");

        // Agent 不携带表单秘密
        let mut agent = target.clone();
        agent.auth_kind = "agent".into();
        let cfg: Value = serde_json::from_str(
            &store
                .assemble_ssh_test(&agent, "ignored-secret", &home, &no_decrypt)
                .unwrap(),
        )
        .unwrap();
        assert_eq!(cfg["ssh"]["auth"], serde_json::json!("Agent"));
        fs::remove_dir_all(dir).unwrap();
        cleanup(&store);
    }

    #[test]
    fn 测试装配跳板凭据与私钥读取错误定位到展开跳数() {
        let store = test_store("test-hop-errors");
        let dir = key_test_dir();
        let key_file = dir.join("hop_key");
        fs::write(&key_file, "HOPKEY").unwrap();
        let missing = "~/missing-key";
        let home = || Some(dir.clone());
        let decrypt = |blob: &str| -> Result<String, squall_core::error::ScError> {
            match blob {
                "blob-good" => Ok("s3cret".into()),
                "blob-pass" => Ok("pp".into()),
                "blob-bad" => Err(squall_core::error::ScError::new(
                    squall_core::error::codes::SECRET_DECRYPT_FAILED,
                    "凭据解密失败",
                )),
                _ => panic!("未预期的密文"),
            }
        };

        // 目标私钥读取失败：定位目标且保留文件原因
        let mut key_target = draft_target("target.example");
        key_target.auth_kind = "key".into();
        key_target.key_path = Some(missing.into());
        let err = store
            .assemble_ssh_test(&key_target, "", &home, &decrypt)
            .unwrap_err();
        assert_eq!(err.code, squall_core::error::codes::LOCAL_IO);
        assert_eq!(err.kind, "key_read");
        assert_eq!(err.role, "target");
        assert_eq!(err.hop_index, None);
        assert_eq!(err.key_reason, Some("notFound"));
        assert_eq!(err.auth_method, Some("key"));
        assert_eq!(err.host.as_deref(), Some("target.example"));

        // 嵌套跳板凭据解密失败：拨号前指出展开后的跳数（inner 第 1 跳）
        let mut inner = sample_bookmark("hop-inner");
        inner.id = "cred-inner".into();
        inner.auth_kind = "password".into();
        inner.secret = Some("blob-bad".into());
        let mut outer = sample_bookmark("hop-outer");
        outer.id = "cred-outer".into();
        outer.auth_kind = "agent".into();
        outer.hops = vec![inner.id.clone()];
        put_raw(&store, inner);
        let outer_id = outer.id.clone();
        put_raw(&store, outer);
        let mut target = draft_target("target.example");
        target.hops = vec![outer_id];
        let err = store
            .assemble_ssh_test(&target, "", &home, &decrypt)
            .unwrap_err();
        assert_eq!(err.code, squall_core::error::codes::SECRET_DECRYPT_FAILED);
        assert_eq!(err.kind, "credential_read");
        assert_eq!(err.role, "hop");
        assert_eq!(err.hop_index, Some(1));
        assert_eq!(err.host.as_deref(), Some("hop-inner"));
        assert_eq!(err.port, Some(22));
        assert_eq!(err.auth_method, Some("password"));

        // 跳板私钥路径失败：定位对应跳板、保留 key_reason
        let mut bad_key = sample_bookmark("hop-bad-key");
        bad_key.id = "key-broken".into();
        bad_key.auth_kind = "key".into();
        bad_key.key_path = Some(missing.into());
        bad_key.secret = None;
        put_raw(&store, bad_key);
        let mut target = draft_target("target.example");
        target.hops = vec!["key-broken".into()];
        let err = store
            .assemble_ssh_test(&target, "", &home, &decrypt)
            .unwrap_err();
        assert_eq!(err.code, squall_core::error::codes::LOCAL_IO);
        assert_eq!(err.kind, "key_read");
        assert_eq!(err.role, "hop");
        assert_eq!(err.hop_index, Some(1));
        assert_eq!(err.key_reason, Some("notFound"));

        // 确认未保存的跳板与可解密跳板：按无凭据/已读值装配
        let mut unsaved = sample_bookmark("hop-unsaved");
        unsaved.id = "unsaved".into();
        unsaved.auth_kind = "password".into();
        unsaved.secret = None;
        put_raw(&store, unsaved);
        let mut saved = sample_bookmark("hop-saved");
        saved.id = "saved".into();
        saved.auth_kind = "password".into();
        saved.secret = Some("blob-good".into());
        put_raw(&store, saved);
        let mut key_hop = sample_bookmark("hop-key");
        key_hop.id = "key-ok".into();
        key_hop.auth_kind = "key".into();
        key_hop.key_path = Some("~/hop_key".into());
        key_hop.secret = Some("blob-pass".into());
        put_raw(&store, key_hop);
        let mut no_pass_key = sample_bookmark("hop-key-nopass");
        no_pass_key.id = "key-nopass".into();
        no_pass_key.auth_kind = "key".into();
        no_pass_key.key_path = Some("~/hop_key".into());
        no_pass_key.secret = None;
        put_raw(&store, no_pass_key);

        let mut target = draft_target("target.example");
        target.hops = vec![
            "unsaved".into(),
            "saved".into(),
            "key-ok".into(),
            "key-nopass".into(),
        ];
        let cfg: Value = serde_json::from_str(
            &store
                .assemble_ssh_test(&target, "", &home, &decrypt)
                .unwrap(),
        )
        .unwrap();
        let hops = cfg["ssh"]["hops"].as_array().unwrap();
        assert_eq!(hops.len(), 4);
        assert_eq!(hops[0]["auth"], serde_json::json!({"Password": {"password": ""}}));
        assert_eq!(hops[1]["auth"], serde_json::json!({"Password": {"password": "s3cret"}}));
        assert_eq!(
            hops[2]["auth"],
            serde_json::json!({"Key": {"private_key": "HOPKEY", "passphrase": "pp"}})
        );
        assert_eq!(
            hops[3]["auth"],
            serde_json::json!({"Key": {"private_key": "HOPKEY"}})
        );
        fs::remove_dir_all(dir).unwrap();
        cleanup(&store);
    }

    #[test]
    fn 测试装配沿用代理与超时设置且不写书签() {
        let store = test_store("test-settings");
        let mut settings = store.settings();
        settings.global_proxy = true;
        settings.default_proxy = "http://default:8080".into();
        settings.ssh_ready_timeout = 42_000;
        settings.keepalive_interval = 15_000;
        settings.keepalive_count = 4;
        store.save_settings(settings).unwrap();
        store.save_bookmark(sample_bookmark("seed"), None).unwrap();

        let dir = store.dir.clone();
        let home = || Some(dir.clone());
        let no_decrypt = |_blob: &str| -> Result<String, squall_core::error::ScError> {
            Ok(String::new())
        };
        let mut target = draft_target("target.example");
        target.keepalive_interval = Some(5);
        let cfg: Value = serde_json::from_str(
            &store
                .assemble_ssh_test(&target, "", &home, &no_decrypt)
                .unwrap(),
        )
        .unwrap();
        assert_eq!(cfg["ssh_ready_timeout"], 42_000);
        assert_eq!(cfg["keepalive_interval_ms"], 5_000);
        assert_eq!(cfg["keepalive_count_max"], 4);
        assert_eq!(cfg["ssh"]["proxy"], "http://default:8080");

        // 书签自带代理优先于全局默认代理
        target.proxy = "socks5://own:1080".into();
        let cfg: Value = serde_json::from_str(
            &store
                .assemble_ssh_test(&target, "", &home, &no_decrypt)
                .unwrap(),
        )
        .unwrap();
        assert_eq!(cfg["ssh"]["proxy"], "socks5://own:1080");

        // 未开启全局代理时测试不携带代理
        let mut settings = store.settings();
        settings.global_proxy = false;
        store.save_settings(settings).unwrap();
        let cfg: Value = serde_json::from_str(
            &store
                .assemble_ssh_test(&target, "", &home, &no_decrypt)
                .unwrap(),
        )
        .unwrap();
        assert!(cfg["ssh"]["proxy"].is_null());

        // 测试装配不写书签、凭据或主机密钥文件
        let before = fs::read(dir.join("bookmarks.json")).unwrap();
        let files_before = fs::read_dir(&dir).unwrap().count();
        let _ = store
            .assemble_ssh_test(&target, "", &home, &no_decrypt)
            .unwrap();
        let after = fs::read(dir.join("bookmarks.json")).unwrap();
        assert_eq!(before, after);
        assert_eq!(fs::read_dir(&dir).unwrap().count(), files_before);
        assert!(!dir.join("known_hosts").exists());
        cleanup(&store);
    }
}
