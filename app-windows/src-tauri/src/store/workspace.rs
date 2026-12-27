use super::{load_json, write_json, Store};
use serde::{Deserialize, Serialize};
use std::{collections::HashSet, fs};

#[derive(Debug, Deserialize, Serialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Workspace {
    version: u32,
    name: String,
    selected_tab: usize,
    tabs: Vec<Tab>,
}

#[derive(Debug, Deserialize, Serialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Tab {
    title: String,
    focused_pane: usize,
    split: Split,
    panes: Vec<Pane>,
}

#[derive(Debug, Deserialize, Serialize)]
#[serde(tag = "kind", rename_all = "camelCase", deny_unknown_fields)]
enum Pane {
    Empty {},
    Local {},
    Bookmark {
        #[serde(rename = "bookmarkId")]
        bookmark_id: String,
    },
}

#[derive(Debug, Deserialize, Serialize)]
#[serde(tag = "kind", rename_all = "camelCase", deny_unknown_fields)]
enum Split {
    Pane {
        index: usize,
    },
    Split {
        axis: Axis,
        ratio: f64,
        top: Box<Split>,
        bottom: Box<Split>,
    },
}

#[derive(Debug, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
enum Axis {
    Horizontal,
    Vertical,
}

impl Split {
    fn visit(&self, remaining: &mut HashSet<usize>) -> bool {
        match self {
            Self::Pane { index } => remaining.remove(index),
            Self::Split {
                ratio, top, bottom, ..
            } => *ratio > 0.0 && *ratio < 1.0 && top.visit(remaining) && bottom.visit(remaining),
        }
    }
}

impl Workspace {
    fn valid(&self) -> bool {
        self.version == 1
            && !self.name.is_empty()
            && self.name.trim() == self.name
            && self.tabs.len() <= 64
            && self.selected_tab < self.tabs.len()
            && self.tabs.iter().all(|tab| {
                let count = tab.panes.len();
                let mut remaining = (0..count).collect();
                (1..=3).contains(&count)
                    && tab.focused_pane < count
                    && tab.split.visit(&mut remaining)
                    && remaining.is_empty()
                    && tab.panes.iter().all(|pane| match pane {
                        Pane::Bookmark { bookmark_id } => !bookmark_id.trim().is_empty(),
                        _ => true,
                    })
            })
    }
}

impl Store {
    fn read_workspaces(&self) -> Result<Vec<Workspace>, String> {
        let path = self.dir.join("workspaces.json");
        if !path.try_exists().map_err(|_| "工作区读取失败")? {
            return Ok(Vec::new());
        }
        let items: Vec<Workspace> = load_json(&path).ok_or("工作区读取失败")?;
        let mut names = HashSet::new();
        if !items
            .iter()
            .all(|item| item.valid() && names.insert(&item.name))
        {
            return Err("工作区数据无效".into());
        }
        Ok(items)
    }

    pub fn list_workspaces(&self) -> Result<Vec<Workspace>, String> {
        let _guard = self.workspace_lock.lock().unwrap();
        self.read_workspaces()
    }

    fn update_workspaces(
        &self,
        edit: impl FnOnce(&mut Vec<Workspace>) -> Result<(), String>,
    ) -> Result<Vec<Workspace>, String> {
        let _guard = self.workspace_lock.lock().unwrap();
        let mut items = self.read_workspaces()?;
        edit(&mut items)?;
        items.sort_by(|a, b| a.name.cmp(&b.name));
        let temp = self.dir.join("workspaces.json.tmp");
        write_json(&temp, &items).map_err(|_| "工作区写入失败")?;
        fs::rename(temp, self.dir.join("workspaces.json")).map_err(|_| "工作区替换失败")?;
        Ok(items)
    }

    pub fn save_workspace(
        &self,
        item: Workspace,
        overwrite: bool,
    ) -> Result<Vec<Workspace>, String> {
        if !item.valid() {
            return Err("工作区数据无效".into());
        }
        self.update_workspaces(|items| {
            match items.iter_mut().find(|entry| entry.name == item.name) {
                Some(old) if overwrite => *old = item,
                None if !overwrite => items.push(item),
                _ => return Err("工作区列表已变化".into()),
            }
            Ok(())
        })
    }

    pub fn delete_workspace(&self, name: &str) -> Result<Vec<Workspace>, String> {
        self.update_workspaces(|items| {
            items.retain(|entry| entry.name != name);
            Ok(())
        })
    }
}
