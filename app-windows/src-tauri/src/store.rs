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
}

impl Default for Settings {
    fn default() -> Self {
        Self {
            font_size: default_font_size(),
            scrollback: default_scrollback(),
            theme: default_theme(),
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

pub struct Store {
    dir: PathBuf,
    bookmarks: Mutex<Vec<Bookmark>>,
    settings: Mutex<Settings>,
}

impl Store {
    pub fn new() -> Self {
        let dir = data_dir();
        let bookmarks = load_json(&dir.join("bookmarks.json")).unwrap_or_default();
        let settings = load_json(&dir.join("settings.json")).unwrap_or_default();
        Self {
            dir,
            bookmarks: Mutex::new(bookmarks),
            settings: Mutex::new(settings),
        }
    }

    pub fn list_bookmarks(&self) -> Vec<Bookmark> {
        let mut items = self.bookmarks.lock().unwrap().clone();
        items.sort_by(|a, b| a.title.to_lowercase().cmp(&b.title.to_lowercase()));
        items
    }

    pub fn save_bookmark(&self, mut item: Bookmark) -> Result<Bookmark, String> {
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
        {
            let mut items = self.bookmarks.lock().unwrap();
            if let Some(existing) = items.iter_mut().find(|b| b.id == item.id) {
                *existing = item.clone();
            } else {
                items.push(item.clone());
            }
        }
        self.persist_bookmarks()?;
        Ok(item)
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
