mod session_hub;

use session_hub::SessionHub;
use std::sync::Arc;
use tauri::ipc::Channel;
use tauri::ipc::InvokeResponseBody;
use tauri::AppHandle;
use tauri::State;

fn err_text(e: squall_core::error::ScError) -> String {
    format!("{}: {}", e.code, e.message)
}

#[tauri::command]
fn create_local_session(
    hub: State<'_, Arc<SessionHub>>,
    app: AppHandle,
    cols: u16,
    rows: u16,
    client_key: String,
    on_data: Channel<InvokeResponseBody>,
) -> Result<u64, String> {
    hub.create_local(app, cols, rows, client_key, on_data).map_err(err_text)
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
fn close_session(hub: State<'_, Arc<SessionHub>>, session_id: u64) {
    hub.close(session_id);
}

#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    tauri::Builder::default()
        .manage(Arc::new(SessionHub::new()))
        .invoke_handler(tauri::generate_handler![
            create_local_session,
            create_ssh_session,
            confirm_host_key,
            answer_auth_prompt,
            write_session,
            resize_session,
            close_session,
        ])
        .run(tauri::generate_context!())
        .expect("Squall 启动失败");
}
