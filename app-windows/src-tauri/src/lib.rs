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
    on_data: Channel<InvokeResponseBody>,
) -> Result<u64, String> {
    hub.create_local(app, cols, rows, on_data).map_err(err_text)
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
fn close_session(hub: State<'_, Arc<SessionHub>>, session_id: u64) {
    hub.close(session_id);
}

#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    tauri::Builder::default()
        .manage(Arc::new(SessionHub::new()))
        .invoke_handler(tauri::generate_handler![
            create_local_session,
            write_session,
            resize_session,
            close_session,
        ])
        .run(tauri::generate_context!())
        .expect("Squall 启动失败");
}
