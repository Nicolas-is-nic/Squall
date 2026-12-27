mod localfs;
mod logging;
mod session_hub;
mod ssh_test;
mod store;

use session_hub::SessionHub;
use ssh_test::SshTestHub;
use store::Bookmark;
use store::QuickCommand;
use store::QuickCommandFolder;
use store::QuickData;
use store::Settings;
use store::TunnelConfig;
use store::Store;
use store::workspace::Workspace;
use std::sync::Arc;
use tauri::ipc::Channel;
use tauri::ipc::InvokeResponseBody;
use tauri::AppHandle;
use tauri::State;
use tauri::Manager;

fn err_text(e: squall_core::error::ScError) -> String {
    format!("{}: {}", e.code, e.message)
}

#[tauri::command]
fn create_local_session(
    hub: State<'_, Arc<SessionHub>>,
    app: AppHandle,
    cols: u16,
    rows: u16,
    command: String,
    terminal_type: String,
    client_key: String,
    on_data: Channel<InvokeResponseBody>,
) -> Result<u64, String> {
    hub.create_local(app, cols, rows, command, terminal_type, client_key, on_data).map_err(err_text)
}

#[tauri::command]
fn write_session(
    hub: State<'_, Arc<SessionHub>>,
    session_id: u64,
    data: String,
) -> Result<(), String> {
    hub.write(session_id, data).map_err(err_text)
}

#[tauri::command]
fn resize_session(
    hub: State<'_, Arc<SessionHub>>,
    session_id: u64,
    cols: u16,
    rows: u16,
) -> Result<(), String> {
    hub.resize(session_id, cols, rows).map_err(err_text)
}

#[tauri::command]
fn create_ssh_session(
    hub: State<'_, Arc<SessionHub>>,
    app: AppHandle,
    cols: u16,
    rows: u16,
    cfg_json: String,
    client_key: String,
    on_data: Channel<InvokeResponseBody>,
) -> Result<u64, String> {
    hub.create_ssh(app, cols, rows, cfg_json, client_key, on_data)
        .map_err(err_text)
}

#[tauri::command]
fn confirm_host_key(
    hub: State<'_, Arc<SessionHub>>,
    session_id: u64,
    accept: bool,
    write_known_hosts: bool,
) -> Result<(), String> {
    hub.confirm_host_key(session_id, accept, write_known_hosts)
        .map_err(err_text)
}

#[tauri::command]
fn answer_auth_prompt(
    hub: State<'_, Arc<SessionHub>>,
    session_id: u64,
    answers: Vec<String>,
) -> Result<(), String> {
    hub.answer(session_id, answers).map_err(err_text)
}

#[tauri::command]
async fn zmodem_send(
    hub: State<'_, Arc<SessionHub>>,
    session_id: u64,
    paths: Vec<String>,
) -> Result<(), String> {
    let hub = hub.inner().clone();
    tauri::async_runtime::spawn_blocking(move || hub.zmodem_send(session_id, paths))
        .await
        .map_err(|e| format!("发送准备任务失败: {e}"))?
        .map_err(err_text)
}

#[tauri::command]
async fn trzsz_send(
    hub: State<'_, Arc<SessionHub>>,
    session_id: u64,
    paths: Vec<String>,
) -> Result<(), String> {
    let hub = hub.inner().clone();
    tauri::async_runtime::spawn_blocking(move || hub.trzsz_send(session_id, paths))
        .await
        .map_err(|e| format!("发送准备任务失败: {e}"))?
        .map_err(err_text)
}

#[tauri::command]
fn xfer_cancel(
    hub: State<'_, Arc<SessionHub>>,
    session_id: u64,
    zmodem: bool,
) -> Result<(), String> {
    hub.xfer_cancel(session_id, zmodem).map_err(err_text)
}

#[tauri::command]
fn tunnel_new(
    hub: State<'_, Arc<SessionHub>>,
    session_id: u64,
    cfg_json: String,
) -> Result<u64, String> {
    hub.tunnel_new(session_id, cfg_json).map_err(err_text)
}

#[tauri::command]
fn tunnel_close(hub: State<'_, Arc<SessionHub>>, session_id: u64, tunnel_id: u64) -> Result<(), String> {
    hub.tunnel_close(session_id, tunnel_id).map_err(err_text)
}

#[tauri::command]
fn list_tunnels(store: State<'_, Arc<Store>>) -> Vec<TunnelConfig> {
    store.list_tunnels()
}

#[tauri::command]
fn save_tunnel(store: State<'_, Arc<Store>>, config: TunnelConfig) -> Vec<TunnelConfig> {
    store.save_tunnel(config)
}

#[tauri::command]
fn delete_tunnel(store: State<'_, Arc<Store>>, id: String) -> Vec<TunnelConfig> {
    store.delete_tunnel(id)
}

#[tauri::command]
fn list_bookmarks(store: State<'_, Arc<Store>>) -> Vec<Bookmark> {
    store.list_bookmarks()
}

#[tauri::command]
fn save_bookmark(
    store: State<'_, Arc<Store>>,
    bookmark: Bookmark,
    password: Option<String>,
) -> Result<Bookmark, String> {
    store.save_bookmark(bookmark, password)
}

#[tauri::command]
fn get_bookmark_password(
    store: State<'_, Arc<Store>>,
    id: String,
) -> Result<String, String> {
    store.bookmark_password(&id).map_err(err_text)
}

#[tauri::command]
fn delete_bookmark(store: State<'_, Arc<Store>>, id: String) -> Result<(), String> {
    store.delete_bookmark(&id)
}

#[tauri::command]
fn list_workspaces(store: State<'_, Arc<Store>>) -> Result<Vec<Workspace>, String> {
    store.list_workspaces()
}

#[tauri::command]
fn save_workspace(
    store: State<'_, Arc<Store>>,
    item: Workspace,
    overwrite: bool,
) -> Result<Vec<Workspace>, String> {
    store.save_workspace(item, overwrite)
}

#[tauri::command]
fn delete_workspace(store: State<'_, Arc<Store>>, name: String) -> Result<Vec<Workspace>, String> {
    store.delete_workspace(&name)
}

/// 连接成功回填：RECENT 排序依据（session_opened 驱动，含断线重连成功）
#[tauri::command]
fn mark_bookmark_connected(store: State<'_, Arc<Store>>, id: String) -> Result<(), String> {
    store.mark_connected(&id)
}

#[tauri::command]
fn list_quick_commands(store: State<'_, Arc<Store>>) -> QuickData {
    store.list_quick()
}

#[tauri::command]
fn save_quick_command(
    store: State<'_, Arc<Store>>,
    item: QuickCommand,
) -> Result<QuickData, String> {
    store.save_quick_command(item)
}

#[tauri::command]
fn delete_quick_command(store: State<'_, Arc<Store>>, id: String) -> Result<QuickData, String> {
    store.delete_quick_command(&id)
}

#[tauri::command]
fn save_quick_folder(
    store: State<'_, Arc<Store>>,
    folder: QuickCommandFolder,
) -> Result<QuickData, String> {
    store.save_quick_folder(folder)
}

#[tauri::command]
fn delete_quick_folder(store: State<'_, Arc<Store>>, id: String) -> Result<QuickData, String> {
    store.delete_quick_folder(&id)
}

#[tauri::command]
fn load_settings(store: State<'_, Arc<Store>>) -> Settings {
    store.settings()
}

#[tauri::command]
fn save_settings(store: State<'_, Arc<Store>>, settings: Settings) -> Result<Settings, String> {
    store.save_settings(settings)
}

#[tauri::command]
async fn sftp_call(
    hub: State<'_, Arc<SessionHub>>,
    session_id: u64,
    op_json: String,
) -> Result<String, String> {
    let hub = hub.inner().clone();
    tauri::async_runtime::spawn_blocking(move || {
        hub.sftp_call(session_id, op_json).map_err(err_text)
    })
    .await
    .map_err(|e| format!("SFTP 调用线程失败: {e}"))?
}

#[tauri::command]
fn sftp_task_new(
    hub: State<'_, Arc<SessionHub>>,
    session_id: u64,
    task_json: String,
) -> Result<u64, String> {
    hub.sftp_task_new(session_id, task_json).map_err(err_text)
}

#[tauri::command]
fn transfer_cancel(
    hub: State<'_, Arc<SessionHub>>,
    session_id: u64,
    task_id: i64,
) -> Result<(), String> {
    hub.transfer_cancel(session_id, task_id).map_err(err_text)
}

#[tauri::command]
fn telemetry_start(
    hub: State<'_, Arc<SessionHub>>,
    session_id: u64,
    interval_secs: u32,
) -> Result<(), String> {
    hub.telemetry_start(session_id, interval_secs)
        .map_err(err_text)
}

#[tauri::command]
fn telemetry_stop(hub: State<'_, Arc<SessionHub>>, session_id: u64) -> Result<(), String> {
    hub.telemetry_stop(session_id).map_err(err_text)
}

#[tauri::command]
fn close_session(hub: State<'_, Arc<SessionHub>>, session_id: u64) {
    hub.close(session_id);
}

/// 按书签连接：跳板链、代理与凭据由后端解析，前端不持有各跳明文口令
#[tauri::command]
fn create_ssh_session_for_bookmark(
    hub: State<'_, Arc<SessionHub>>,
    store: State<'_, Arc<Store>>,
    app: AppHandle,
    bookmark_id: String,
    cols: u16,
    rows: u16,
    client_key: String,
    on_data: Channel<InvokeResponseBody>,
) -> Result<u64, String> {
    let cfg = store.connection_cfg_json(&bookmark_id)?;
    hub.create_ssh(app, cols, rows, cfg, client_key, on_data)
        .map_err(err_text)
}

/// 发起 SSH 连接测试：测试请求按窗口与请求标识登记，事件走专用 Channel，不进入正式会话
#[tauri::command]
async fn start_ssh_test(
    hub: State<'_, Arc<SshTestHub>>,
    window: tauri::Window,
    request_id: String,
    bookmark: Bookmark,
    password: String,
    on_event: Channel<serde_json::Value>,
) -> Result<(), String> {
    let hub = hub.inner().clone();
    hub.start(window.label(), request_id, bookmark, password, on_event)
        .await
        .map_err(err_text)
}

/// 仅本次信任或拒绝测试主机指纹，不写入 known_hosts
#[tauri::command]
fn confirm_ssh_test_host_key(
    hub: State<'_, Arc<SshTestHub>>,
    window: tauri::Window,
    request_id: String,
    prompt_id: u64,
    accept: bool,
) -> Result<(), String> {
    hub.confirm_host_key(window.label(), &request_id, prompt_id, accept)
        .map_err(err_text)
}

/// 提交测试交互认证回答（按请求、轮次与提示类型匹配）
#[tauri::command]
fn answer_ssh_test(
    hub: State<'_, Arc<SshTestHub>>,
    window: tauri::Window,
    request_id: String,
    prompt_id: u64,
    answers: Vec<String>,
) -> Result<(), String> {
    hub.answer(window.label(), &request_id, prompt_id, answers)
        .map_err(err_text)
}

/// 停止测试并等待回调静默（幂等）
#[tauri::command]
async fn close_ssh_test(
    hub: State<'_, Arc<SshTestHub>>,
    window: tauri::Window,
    request_id: String,
) -> Result<(), String> {
    let hub = hub.inner().clone();
    let window = window.label().to_string();
    tauri::async_runtime::spawn_blocking(move || hub.close(&window, &request_id))
        .await
        .map_err(|err| format!("测试关闭线程失败: {err}"))?
        .map_err(err_text)
}

#[tauri::command]
fn list_folders(store: State<'_, Arc<Store>>) -> Vec<String> {
    store.list_folders()
}

#[tauri::command]
fn add_folder(store: State<'_, Arc<Store>>, name: String) -> Result<Vec<String>, String> {
    store.add_folder(&name)
}

#[tauri::command]
fn remove_folder(store: State<'_, Arc<Store>>, name: String) -> Result<Vec<String>, String> {
    store.remove_folder(&name)
}

#[tauri::command]
fn delete_folder_cascade(store: State<'_, Arc<Store>>, name: String) -> Result<(), String> {
    store.delete_folder_cascade(&name)
}

#[derive(Clone, serde::Serialize)]
#[serde(rename_all = "camelCase")]
struct ExportResult {
    file: Vec<u8>,
    undecryptable: usize,
}

/// 导出书签：口令加密为 SQEXPORT 二进制文件（与 macOS 格式一致）
#[tauri::command]
async fn export_bookmarks(
    store: State<'_, Arc<Store>>,
    passphrase: String,
) -> Result<ExportResult, String> {
    if passphrase.is_empty() {
        return Err("导出密码不能为空".into());
    }
    let store = store.inner().clone();
    tauri::async_runtime::spawn_blocking(move || {
        let (json, undecryptable) = store.export_bookmarks()?;
        let file_b64 =
            squall_core::secret::export(&json, &passphrase).map_err(err_text)?;
        let file = base64_decode(&file_b64)?;
        Ok(ExportResult {
            file,
            undecryptable,
        })
    })
    .await
    .map_err(|err| format!("导出线程失败: {err}"))?
}

/// 导入书签：解密后按判重键合并，id 撞车重映射并同步跳板引用
#[tauri::command]
async fn import_bookmarks(
    store: State<'_, Arc<Store>>,
    passphrase: String,
    data: Vec<u8>,
) -> Result<store::ImportOutcome, String> {
    let store = store.inner().clone();
    tauri::async_runtime::spawn_blocking(move || {
        let file_b64 = base64_encode(&data);
        let json = squall_core::secret::import(&file_b64, &passphrase).map_err(err_text)?;
        store.import_bookmarks(&json)
    })
    .await
    .map_err(|err| format!("导入线程失败: {err}"))?
}

/// 导出文件与 macOS 一致为二进制：核心返回的 base64 在此解码
fn base64_decode(text: &str) -> Result<Vec<u8>, String> {
    use base64::Engine;
    base64::engine::general_purpose::STANDARD
        .decode(text)
        .map_err(|err| format!("导出文件编码失败: {err}"))
}

fn base64_encode(data: &[u8]) -> String {
    use base64::Engine;
    base64::engine::general_purpose::STANDARD.encode(data)
}

#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    // 日志最先初始化：后续所有错误与事件可落盘
    crate::logging::init(&store::data_dir());
    // 外部编辑器暂存根：启动清空，避免残留过期副本（暂存目录只存活于单次运行）
    let _ = std::fs::remove_dir_all(store::data_dir().join("editor-staging"));
    let store = Arc::new(Store::new());
    tauri::Builder::default()
        // 单实例锁必须最先注册：二次启动时取消最小化并聚焦已有窗口
        .plugin(tauri_plugin_single_instance::init(|app, _args, _cwd| {
            if let Some(window) = app.get_webview_window("main") {
                let _ = window.unminimize();
                let _ = window.set_focus();
            }
        }))
        .plugin(tauri_plugin_dialog::init())
        .manage(Arc::new(SessionHub::new()))
        .manage(Arc::clone(&store))
        .manage(Arc::new(SshTestHub::new(store)))
        .on_window_event(|window, event| {
            if matches!(
                event,
                tauri::WindowEvent::CloseRequested { .. } | tauri::WindowEvent::Destroyed
            ) {
                if let Some(hub) = window.try_state::<Arc<SshTestHub>>() {
                    hub.close_window(window.label());
                }
            }
        })
        .invoke_handler(tauri::generate_handler![
            create_local_session,
            create_ssh_session,
            create_ssh_session_for_bookmark,
            confirm_host_key,
            answer_auth_prompt,
            start_ssh_test,
            confirm_ssh_test_host_key,
            answer_ssh_test,
            close_ssh_test,
            write_session,
            zmodem_send,
            trzsz_send,
            xfer_cancel,
            tunnel_new,
            tunnel_close,
            list_tunnels,
            save_tunnel,
            delete_tunnel,
            resize_session,
            close_session,
            list_bookmarks,
            save_bookmark,
            get_bookmark_password,
            delete_bookmark,
            mark_bookmark_connected,
            list_workspaces,
            save_workspace,
            delete_workspace,
            list_quick_commands,
            save_quick_command,
            delete_quick_command,
            save_quick_folder,
            delete_quick_folder,
            list_folders,
            add_folder,
            remove_folder,
            delete_folder_cascade,
            export_bookmarks,
            import_bookmarks,
            load_settings,
            save_settings,
            sftp_call,
            sftp_task_new,
            transfer_cancel,
            telemetry_start,
            telemetry_stop,
            localfs::local_home,
            localfs::local_list,
            localfs::local_batch_names,
            localfs::local_batch_probe,
            localfs::local_mkdir,
            localfs::local_mkdir_all,
            localfs::local_rename,
            localfs::local_remove,
            localfs::local_exists,
            localfs::local_size,
            localfs::local_stat,
            localfs::local_read_text,
            localfs::local_read_bytes,
            localfs::local_write_bytes,
            localfs::editor_staging_root,
            localfs::editor_file_version,
            localfs::editor_snapshot_create,
            localfs::editor_snapshot_remove,
            localfs::open_with_app,
            localfs::recycle_path,
        ])
        .run(tauri::generate_context!())
        .expect("Squall 启动失败");
}
