//! Windows 端本地数据：书签与设置。
//!
//! 先用 JSON 落盘，字段与 macOS 书签保持同名，后续可平滑迁到 SQLite。
//! 密码不落盘；连接书签时由用户输入，避免在首版引入第二套密钥派生。

use serde::Deserialize;
use serde::Serialize;
use std::fs;
use std::path::Path;
use std::path::PathBuf;
use std::sync::Mutex;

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
    #[serde(default)]
    pub category: String,
    #[serde(default)]
    pub tags: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub secret: Option<String>,
    #[serde(default)]
    pub has_password: bool,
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
}

impl Default for Settings {
    fn default() -> Self {
        Self {
            font_size: default_font_size(),
            scrollback: default_scrollback(),
            theme: default_theme(),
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
            show_size: true,
            show_mtime: true,
            global_proxy: false,
            default_proxy: String::new(),
            auto_reconnect: true,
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
    "dark".to_string()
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
    10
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

pub struct Store {
    dir: PathBuf,
    bookmarks: Mutex<Vec<Bookmark>>,
    settings: Mutex<Settings>,
    secret_ready: bool,
}

impl Store {
    pub fn new() -> Self {
        let dir = data_dir();
        let bookmarks = load_json(&dir.join("bookmarks.json")).unwrap_or_default();
        let settings = load_json(&dir.join("settings.json")).unwrap_or_default();
        let secret_ready = init_secret(&dir);
        Self {
            dir,
            bookmarks: Mutex::new(bookmarks),
            settings: Mutex::new(settings),
            secret_ready,
        }
    }

    pub fn list_bookmarks(&self) -> Vec<Bookmark> {
        let mut items = self.bookmarks.lock().unwrap().clone();
        for item in &mut items {
            item.has_password = item.secret.is_some();
            item.secret = None;
        }
        items.sort_by(|a, b| a.title.to_lowercase().cmp(&b.title.to_lowercase()));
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
        let existing_secret = self
            .bookmarks
            .lock()
            .unwrap()
            .iter()
            .find(|b| b.id == item.id)
            .and_then(|b| b.secret.clone());
        if let Some(pw) = password {
            if pw.trim().is_empty() {
                item.secret = existing_secret;
            } else {
                if !self.secret_ready {
                    return Err("凭据模块不可用，无法保存密码".into());
                }
                let blob = squall_core::secret::encrypt(&pw).map_err(|e| e.message)?;
                item.secret = Some(blob);
            }
        } else {
            item.secret = existing_secret;
        }
        item.has_password = item.secret.is_some();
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

    pub fn bookmark_password(&self, id: &str) -> Result<String, String> {
        let items = self.bookmarks.lock().unwrap();
        let item = items
            .iter()
            .find(|b| b.id == id)
            .ok_or_else(|| "书签不存在".to_string())?;
        let blob = item
            .secret
            .as_ref()
            .ok_or_else(|| "该主机未保存密码".to_string())?;
        let plain = squall_core::secret::decrypt(blob).map_err(|e| e.message)?;
        Ok(plain.as_str().to_string())
    }

    pub fn delete_bookmark(&self, id: &str) -> Result<(), String> {
        {
            let mut items = self.bookmarks.lock().unwrap();
            items.retain(|b| b.id != id);
        }
        self.persist_bookmarks()
    }

    pub fn settings(&self) -> Settings {
        self.settings.lock().unwrap().clone()
    }

    pub fn save_settings(&self, mut value: Settings) -> Result<Settings, String> {
        value.font_size = value.font_size.clamp(8, 40);
        value.ssh_ready_timeout = value.ssh_ready_timeout.clamp(1_000, 300_000);
        value.keepalive_interval = value.keepalive_interval.clamp(1_000, 300_000);
        value.keepalive_count = value.keepalive_count.clamp(1, 100);
        if !matches!(value.cursor_style.as_str(), "block" | "underline" | "bar") {
            value.cursor_style = default_cursor_style();
        }
        if !matches!(value.drag_drop.as_str(), "ask" | "overwrite" | "skip") {
            value.drag_drop = default_drag_drop();
        }
        value.scrollback = value.scrollback.clamp(100, 100_000);
        if value.theme != "dark" && value.theme != "light" {
            value.theme = default_theme();
        }
        *self.settings.lock().unwrap() = value.clone();
        write_json(&self.dir.join("settings.json"), &value)?;
        Ok(value)
    }

    fn persist_bookmarks(&self) -> Result<(), String> {
        let items = self.bookmarks.lock().unwrap().clone();
        write_json(&self.dir.join("bookmarks.json"), &items)
    }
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

fn data_dir() -> PathBuf {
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
