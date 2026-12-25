//! C ABI 导出（前缀 sc_，契约见设计文档 4.2/4.3 与 common/ 契约文件）。
//!
//! 约定：
//! - 所有导出函数经 panic_guard 包裹（设计文档 4.5）
//! - 返回 sc_result 的函数：code 为 0 成功；message 用毕须 sc_result_free
//! - sc_session_new 失败返回 NULL，错误经出参 result 送达，不产生第二种错误通道
//! - 回调内禁止调用任何 sc_* 函数（重入禁止）
//! - sc_session_close 幂等；返回后保证该句柄回调静默

// C ABI 函数按约定接收裸指针并由 C/Swift 调用方保证有效性，不标记 unsafe
#![allow(clippy::not_unsafe_ptr_arg_deref)]

// edition 2024 起导出符号属性需 unsafe 形式
use crate::error::codes;
use crate::error::ScError;
use crate::error::ScResult;
use crate::panic_guard::guard_opt;
use crate::panic_guard::guard_result;
use crate::session::Session;
use crate::session::SessionConfig;
use std::ffi::c_char;
use std::ffi::c_void;
use std::sync::Mutex;
use std::sync::Arc;

/// 句柄类型：即 Session 裸指针
pub type ScHandle = *mut c_void;

// ---- 会话生命周期 ----

/// 创建会话。cfg_json 见 SessionConfig（kind="local" 为本地 PTY，ssh 分支 M1 接入）。
/// 成功返回句柄；失败返回 NULL 且 result 出参携带错误（需 sc_result_free）。
#[unsafe(no_mangle)]
pub extern "C" fn sc_session_new(cfg_json: *const c_char, result: *mut ScResult) -> ScHandle {
    let (handle, res) = guard_opt(|| -> Result<ScHandle, ScError> {
        if cfg_json.is_null() || result.is_null() {
            return Err(ScError::new(codes::INVALID_ARG, "cfg_json 或 result 为空指针"));
        }
        // 安全：cfg_json 指向调用方传入的 NUL 结尾 C 字符串，仅在此处读取
        let cfg_cstr = unsafe { std::ffi::CStr::from_ptr(cfg_json) };
        let cfg_str = cfg_cstr
            .to_str()
            .map_err(|_| ScError::new(codes::INVALID_CONFIG, "cfg_json 非 UTF-8"))?;
        let cfg: SessionConfig = serde_json::from_str(cfg_str)
            .map_err(|e| ScError::new(codes::INVALID_CONFIG, format!("cfg_json 解析失败: {e}")))?;
        match cfg.kind.as_str() {
            "local" => {
                let session = Session::new_local(&cfg)?;
                // 句柄交由 Swift 侧持有；close 时收回
                Ok(Arc::into_raw(session) as ScHandle)
            }
            "ssh" => {
                let ssh_cfg = cfg.ssh.clone().ok_or_else(|| {
                    ScError::new(codes::INVALID_CONFIG, "kind=ssh 需要 ssh 配置字段")
                })?;
                let session = Session::new_ssh(&cfg, ssh_cfg);
                Ok(Arc::into_raw(session) as ScHandle)
            }
            other => Err(ScError::new(
                codes::INVALID_CONFIG,
                format!("未支持的会话种类: {other}"),
            )),
        }
    });
    // 安全：result 出参由调用方分配，此处写入
    unsafe { *result = res };
    handle.unwrap_or(std::ptr::null_mut())
}

/// 关闭会话：幂等；取消并回收全部资源，返回后保证回调静默。
/// 关闭后句柄仍可安全传入 sc_*（返回错误），Session 本体由墓园保活至进程结束。
#[unsafe(no_mangle)]
pub extern "C" fn sc_session_close(handle: ScHandle) {
    guard_result(|| {
        let session = session_from(handle)?;
        // 安全：收回句柄所有权执行关闭，随后存入墓园保证幂等 close 不悬空
        let arc = unsafe { Arc::from_raw(session) };
        arc.close();
        graveyard().lock().unwrap().push(arc);
        Ok(())
    });
}

/// host key 确认回流（2FA/键盘交互见 sc_session_answer）
#[unsafe(no_mangle)]
pub extern "C" fn sc_session_confirm_host_key(
    handle: ScHandle,
    accept: bool,
    write_known_hosts: bool,
) -> ScResult {
    guard_result(|| {
        let session = session_from(handle)?;
        session.confirm_host_key(accept, write_known_hosts)
    })
}

/// 键盘交互（2FA）应答回流；responses_json 为字符串数组
#[unsafe(no_mangle)]
pub extern "C" fn sc_session_answer(handle: ScHandle, responses_json: *const c_char) -> ScResult {
    guard_result(|| {
        let session = session_from(handle)?;
        if responses_json.is_null() {
            return Err(ScError::new(codes::INVALID_ARG, "responses_json 为空指针"));
        }
        // 安全：指针指向调用方持有的 NUL 结尾 JSON 文本
        let text = unsafe { std::ffi::CStr::from_ptr(responses_json) }
            .to_str()
            .map_err(|_| ScError::new(codes::INVALID_ARG, "responses_json 非 UTF-8"))?;
        let answers: Vec<String> = serde_json::from_str(text)
            .map_err(|e| ScError::new(codes::INVALID_ARG, format!("responses_json 解析失败: {e}")))?;
        session.answer_interactive(answers)
    })
}

// 测试请求仅在启动至关闭期间登记。关闭期间保持串行，重复关闭也须等回调静默。
static SSH_TESTS: std::sync::LazyLock<Mutex<std::collections::HashMap<String, Arc<crate::ssh_test::SshTest>>>> =
    std::sync::LazyLock::new(|| Mutex::new(std::collections::HashMap::new()));

fn ssh_test_request(id: *const c_char) -> Result<Arc<crate::ssh_test::SshTest>, ScError> {
    let id = parse_cstr(id, "request_id")?;
    SSH_TESTS.lock().unwrap().get(&id).cloned().ok_or_else(|| {
        ScError::new(codes::ANSWER_WITHOUT_PROMPT, "测试请求已结束")
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn sc_ssh_test_start(
    request_id: *const c_char,
    cfg_json: *const c_char,
    cb: Option<crate::session::EventCallback>,
    user: *mut c_void,
) -> ScResult {
    guard_result(|| {
        let id = parse_cstr(request_id, "request_id")?;
        let cb = cb.ok_or_else(|| ScError::new(codes::INVALID_ARG, "测试回调为空"))?;
        if id.is_empty() || cfg_json.is_null() {
            return Err(ScError::new(codes::INVALID_ARG, "请求标识或配置为空"));
        }
        // 安全：调用方保证配置字符串在启动返回前有效，解析过程只借用它。
        let cfg = unsafe { std::ffi::CStr::from_ptr(cfg_json) }.to_str()
            .map_err(|_| ScError::new(codes::INVALID_CONFIG, "测试配置编码无效"))?;
        let mut tests = SSH_TESTS.lock().unwrap();
        if tests.contains_key(&id) {
            return Err(ScError::new(codes::INVALID_ARG, "测试请求标识重复"));
        }
        // 调用方持有上下文至关闭返回，核心仅原样回传其地址。
        let context = user as usize;
        let request = crate::ssh_test::SshTest::start(id.clone(), cfg, move |event| {
            let json = format!("{event}");
            cb(context as *mut c_void, json.as_ptr().cast(), json.len());
        })?;
        tests.insert(id, request);
        Ok(())
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn sc_ssh_test_confirm_host_key(
    request_id: *const c_char,
    prompt_id: u64,
    accept: bool,
) -> ScResult {
    guard_result(|| ssh_test_request(request_id)?.confirm_host_key(prompt_id, accept))
}

#[unsafe(no_mangle)]
pub extern "C" fn sc_ssh_test_answer(
    request_id: *const c_char,
    prompt_id: u64,
    responses_json: *const c_char,
) -> ScResult {
    guard_result(|| {
        let request = ssh_test_request(request_id)?;
        if responses_json.is_null() {
            return Err(ScError::new(codes::INVALID_ARG, "测试回答为空指针"));
        }
        // 安全：调用方保证回答数组在本次调用中为有效的空字符结尾字符串。
        let bytes = unsafe { std::ffi::CStr::from_ptr(responses_json) }.to_bytes();
        let answers = serde_json::from_slice(bytes)
            .map_err(|_| ScError::new(codes::INVALID_ARG, "测试回答格式无效"))?;
        request.answer(prompt_id, answers)
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn sc_ssh_test_close(request_id: *const c_char) -> ScResult {
    guard_result(|| {
        let id = parse_cstr(request_id, "request_id")?;
        let mut tests = SSH_TESTS.lock().unwrap();
        if let Some(request) = tests.remove(&id) {
            request.close();
        }
        Ok(())
    })
}

/// 已关闭会话墓园：保持 Session 内存有效，幂等 close 与后续调用可安全解引用
fn graveyard() -> &'static Mutex<Vec<Arc<Session>>> {
    static GRAVEYARD: std::sync::OnceLock<Mutex<Vec<Arc<Session>>>> = std::sync::OnceLock::new();
    GRAVEYARD.get_or_init(|| Mutex::new(Vec::new()))
}

/// 注册终端数据回调（热路径）。注册前到达的数据由 Rust 缓冲，注册后补投。
#[unsafe(no_mangle)]
pub extern "C" fn sc_set_data_cb(
    handle: ScHandle,
    cb: crate::session::DataCallback,
    user: *mut c_void,
) {
    guard_result(|| {
        let session = session_from(handle)?;
        session.set_data_cb(cb, user);
        Ok(())
    });
}

/// 注册控制事件回调（冷路径）。注册前产生的事件入待发队列，注册后补投。
#[unsafe(no_mangle)]
pub extern "C" fn sc_set_event_cb(
    handle: ScHandle,
    cb: crate::session::EventCallback,
    user: *mut c_void,
) {
    guard_result(|| {
        let session = session_from(handle)?;
        session.set_event_cb(cb, user);
        Ok(())
    });
}

/// 向终端写入（键盘输入）。禁止在回调内调用。
#[unsafe(no_mangle)]
pub extern "C" fn sc_session_write(handle: ScHandle, buf: *const u8, len: usize) -> ScResult {
    guard_result(|| {
        if buf.is_null() && len > 0 {
            return Err(ScError::new(codes::INVALID_ARG, "buf 为空指针但 len>0"));
        }
        let session = session_from(handle)?;
        // 安全：buf 指向调用方缓冲区，仅拷贝长度 len 的字节
        let bytes: &[u8] = if len == 0 {
            &[]
        } else {
            unsafe { std::slice::from_raw_parts(buf, len) }
        };
        session.write(bytes)
    })
}

/// 调整终端尺寸
#[unsafe(no_mangle)]
pub extern "C" fn sc_session_resize(handle: ScHandle, cols: u16, rows: u16) -> ScResult {
    guard_result(|| {
        let session = session_from(handle)?;
        session.resize(cols, rows)
    })
}

/// 启动遥测采样（M-T2：独立 exec 通道周期读 /proc；幂等；本地会话/墓园句柄报错）
/// 安全：handle 由 Swift 持有；句柄仅读取，不收回所有权
#[unsafe(no_mangle)]
pub extern "C" fn sc_session_telemetry_start(handle: ScHandle, interval_secs: u32) -> ScResult {
    guard_result(|| {
        let ptr = session_from(handle)?;
        // 墓园/已关闭句柄直接报错（对照 sftp 的 is_closed 前置检查模式）
        if ptr.is_closed() {
            return Err(ScError::new(codes::PEER_CLOSED, "会话已关闭，无法启动遥测"));
        }
        // 计数安全（review P1）：先 increment_strong_count 再 from_raw，arc 正常 drop 恰好
        // 抵消增量——start 内 panic 被 catch_unwind 展开时不会误释放 Session
        // （曾 from_raw+forget 组合在 unwind 下计数失衡 → Swift 句柄悬垂 UAF）
        // 安全：ptr 来自 session_from（非空、Swift 持有的会话指针），仅增减引用计数
        unsafe { Arc::increment_strong_count(ptr) };
        let arc = unsafe { Arc::from_raw(ptr) };
        crate::telemetry::start(&arc, interval_secs)
    })
}

/// 停止遥测采样（幂等；stop 后在途轮不再 emit）
#[unsafe(no_mangle)]
pub extern "C" fn sc_session_telemetry_stop(handle: ScHandle) -> ScResult {
    guard_result(|| {
        let session = session_from(handle)?;
        crate::telemetry::stop(session);
        Ok(())
    })
}

/// 释放 sc_result 的 message 内存（幂等，空指针安全）
#[unsafe(no_mangle)]
pub extern "C" fn sc_result_free(result: *mut ScResult) {
    if !result.is_null() {
        // 安全：result 指向调用方持有的结构，仅操作其字段
        unsafe { (*result).free() };
    }
}

/// 仅测试用：人为触发 panic，验证 catch_unwind 防护（设计文档 9.2）
#[unsafe(no_mangle)]
pub extern "C" fn sc_test_panic() -> ScResult {
    guard_result(|| -> Result<(), ScError> {
        panic!("测试用人为 panic");
    })
}

// ---- SFTP（M2）----

/// 轻量 SFTP 操作（realpath/stat/mkdir/rename/setstat 等）：同步返回 JSON 结果。
/// 含网络往返，仅可在后台线程/非 MainActor 调用（契约 4.2）；结果用毕须 sc_value_free。
#[unsafe(no_mangle)]
pub extern "C" fn sc_sftp_call(
    handle: ScHandle,
    op_json: *const c_char,
    result: *mut ScResult,
) -> crate::error::ScValue {
    let (value, res) = guard_opt(|| -> Result<crate::error::ScValue, ScError> {
        if op_json.is_null() || result.is_null() {
            return Err(ScError::new(codes::INVALID_ARG, "op_json 或 result 为空指针"));
        }
        // 安全：op_json 指向调用方持有的 NUL 结尾 JSON 文本，仅在此处读取
        let text = unsafe { std::ffi::CStr::from_ptr(op_json) }
            .to_str()
            .map_err(|_| ScError::new(codes::INVALID_ARG, "op_json 非 UTF-8"))?;
        let op: serde_json::Value = serde_json::from_str(text)
            .map_err(|e| ScError::new(codes::INVALID_ARG, format!("op_json 解析失败: {e}")))?;
        let session = session_from(handle)?;
        let out = crate::sftp::sftp_call(session, &op)?;
        Ok(crate::error::ScValue::from_json(out.to_string()))
    });
    // 安全：result 出参由调用方分配，此处写入
    unsafe { *result = res };
    value.unwrap_or_else(crate::error::ScValue::null)
}

/// 大任务（list/upload/download）：立即返回任务号，进度与结果经事件送达
/// （sftp_task_progress 节流 100ms/1%；sftp_task_done 含结果或错误码）。
/// 任务与会话生命周期绑定：close 即取消。
#[unsafe(no_mangle)]
pub extern "C" fn sc_sftp_task_new(
    handle: ScHandle,
    task_json: *const c_char,
    result: *mut ScResult,
) -> i64 {
    let (task_id, res) = guard_opt(|| -> Result<i64, ScError> {
        if task_json.is_null() || result.is_null() {
            return Err(ScError::new(codes::INVALID_ARG, "task_json 或 result 为空指针"));
        }
        // 安全：task_json 指向调用方持有的 NUL 结尾 JSON 文本，仅在此处读取
        let text = unsafe { std::ffi::CStr::from_ptr(task_json) }
            .to_str()
            .map_err(|_| ScError::new(codes::INVALID_ARG, "task_json 非 UTF-8"))?;
        let task: serde_json::Value = serde_json::from_str(text)
            .map_err(|e| ScError::new(codes::INVALID_ARG, format!("task_json 解析失败: {e}")))?;
        let session = session_from(handle)?;
        // task_new 需要持有 Arc 让后台任务续命；先增计数再 from_raw，arc 正常 drop 抵消增量
        unsafe { Arc::increment_strong_count(session) };
        let arc = unsafe { Arc::from_raw(session) };
        let id = crate::sftp::task_new(&arc, &task)?;
        Ok(id as i64)
    });
    // 安全：result 出参由调用方分配，此处写入
    unsafe { *result = res };
    task_id.unwrap_or(0)
}

/// 任务级取消（SFTP 域；与 zmodem/trzsz 的会话级取消分界明确）
#[unsafe(no_mangle)]
pub extern "C" fn sc_transfer_cancel(handle: ScHandle, task_id: i64) -> ScResult {
    guard_result(|| {
        let session = session_from(handle)?;
        let state = session.sftp.lock().unwrap();
        match state.as_ref() {
            Some(st) if st.cancel(task_id as u64) => Ok(()),
            Some(_) => Err(ScError::new(codes::SFTP_CANCELLED, "任务不存在或已结束")),
            None => Err(ScError::new(codes::SFTP_NO_SESSION, "会话未初始化 SFTP")),
        }
    })
}

/// 建立隧道（M3）：tunnel_json {"kind":"L"|"R"|"D","bind_host","bind_port","dest_host","dest_port"}
/// 返回隧道号；状态经 tunnel_state 事件送达（active/failed/closed）。
#[unsafe(no_mangle)]
pub extern "C" fn sc_tunnel_new(
    handle: ScHandle,
    tunnel_json: *const c_char,
    result: *mut ScResult,
) -> i64 {
    let (tunnel_id, res) = guard_opt(|| -> Result<i64, ScError> {
        if tunnel_json.is_null() || result.is_null() {
            return Err(ScError::new(codes::INVALID_ARG, "tunnel_json 或 result 为空指针"));
        }
        // 安全：tunnel_json 指向调用方持有的 NUL 结尾 JSON 文本，仅在此处读取
        let text = unsafe { std::ffi::CStr::from_ptr(tunnel_json) }
            .to_str()
            .map_err(|_| ScError::new(codes::INVALID_ARG, "tunnel_json 非 UTF-8"))?;
        let cfg: serde_json::Value = serde_json::from_str(text)
            .map_err(|e| ScError::new(codes::INVALID_ARG, format!("tunnel_json 解析失败: {e}")))?;
        let session = session_from(handle)?;
        let id = crate::tunnel::tunnel_new(session, &cfg)?;
        Ok(id as i64)
    });
    // 安全：result 出参由调用方分配，此处写入
    unsafe { *result = res };
    tunnel_id.unwrap_or(0)
}

/// 关闭隧道（幂等；L/D 停监听，R 撤销服务端转发）
#[unsafe(no_mangle)]
pub extern "C" fn sc_tunnel_close(handle: ScHandle, tunnel_id: i64) -> ScResult {
    guard_result(|| {
        let session = session_from(handle)?;
        crate::tunnel::tunnel_close(session, tunnel_id as u64)
    })
}

/// 本地发起 zmodem 发送（远端已运行 rz；文件列表为本地绝对路径数组）
#[unsafe(no_mangle)]
pub extern "C" fn sc_zmodem_send(handle: ScHandle, paths_json: *const c_char) -> ScResult {
    guard_result(|| {
        let paths = parse_paths(paths_json)?;
        let session = session_from(handle)?;
        crate::xfer::zmodem_send(session, &paths)
    })
}

/// 本地发起 trzsz 发送（远端已运行 trz）
#[unsafe(no_mangle)]
pub extern "C" fn sc_trzsz_send(handle: ScHandle, paths_json: *const c_char) -> ScResult {
    guard_result(|| {
        let paths = parse_paths(paths_json)?;
        let session = session_from(handle)?;
        crate::xfer::trzsz_send(session, &paths)
    })
}

/// 会话级取消：zmodem 发 8×CAN 恢复序列；trzsz 发 fail 行
#[unsafe(no_mangle)]
pub extern "C" fn sc_zmodem_cancel(handle: ScHandle) -> ScResult {
    guard_result(|| {
        let session = session_from(handle)?;
        crate::xfer::cancel(session, "zmodem")
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn sc_trzsz_cancel(handle: ScHandle) -> ScResult {
    guard_result(|| {
        let session = session_from(handle)?;
        crate::xfer::cancel(session, "trzsz")
    })
}

/// paths_json 解析：字符串数组
fn parse_paths(paths_json: *const c_char) -> Result<Vec<String>, ScError> {
    if paths_json.is_null() {
        return Err(ScError::new(codes::INVALID_ARG, "paths_json 为空指针"));
    }
    // 安全：paths_json 指向调用方持有的 NUL 结尾 JSON 文本，仅在此处读取
    let text = unsafe { std::ffi::CStr::from_ptr(paths_json) }
        .to_str()
        .map_err(|_| ScError::new(codes::INVALID_ARG, "paths_json 非 UTF-8"))?;
    serde_json::from_str(text)
        .map_err(|e| ScError::new(codes::INVALID_ARG, format!("paths_json 解析失败: {e}")))
}

/// 释放 sc_value 的 json 内存（幂等，空指针安全）
#[unsafe(no_mangle)]
pub extern "C" fn sc_value_free(value: *mut crate::error::ScValue) {
    if !value.is_null() {
        // 安全：value 指向调用方持有的结构，仅操作其字段
        unsafe { (*value).free() };
    }
}


// ---- 内部工具 ----
/// 句柄转会话引用（借用，不收回所有权）
fn session_from(handle: ScHandle) -> Result<&'static Session, ScError> {
    if handle.is_null() {
        return Err(ScError::new(codes::NULL_HANDLE, "句柄为空"));
    }
    // 安全：句柄由 sc_session_new 产生且未 close；调用方保证生命周期内使用
    Ok(unsafe { &*(handle as *const Session) })
}


// ---- 凭据加密存储（方案 B；无句柄域，全局单例） ----

/// 生成 32B 随机 salt（base64）——Swift 落库后经 sc_secret_init 传回
#[unsafe(no_mangle)]
pub extern "C" fn sc_secret_gen_salt(result: *mut ScResult) -> crate::error::ScValue {
    let (value, res) = guard_opt(|| -> Result<crate::error::ScValue, ScError> {
        if result.is_null() {
            return Err(ScError::new(codes::INVALID_ARG, "result 为空指针"));
        }
        let salt = crate::secret::gen_salt()?;
        Ok(crate::error::ScValue::from_json(
            serde_json::json!({ "salt": salt }).to_string(),
        ))
    });
    // 安全：result 出参由调用方分配，此处写入
    if !result.is_null() {
        unsafe { *result = res };
    }
    value.unwrap_or_else(crate::error::ScValue::null)
}

/// 幂等初始化：cfg_json = {"salt_b64":"...","device_dir":"..."}；失败可重试
#[unsafe(no_mangle)]
pub extern "C" fn sc_secret_init(cfg_json: *const c_char) -> ScResult {
    guard_result(|| {
        let text = parse_cstr(cfg_json, "cfg_json")?;
        crate::secret::init(&text)
    })
}

/// 本机加密：plain → {"blob":"base64(nonce||ct+tag)"}
#[unsafe(no_mangle)]
pub extern "C" fn sc_secret_encrypt(plain: *const c_char, result: *mut ScResult) -> crate::error::ScValue {
    secret_value_call(plain, result, |text| {
        let blob = crate::secret::encrypt(&text)?;
        Ok(serde_json::json!({ "blob": blob }))
    })
}

/// 本机解密：blob → {"plain":"..."}（明文用毕 sc_value_free 会覆写）
#[unsafe(no_mangle)]
pub extern "C" fn sc_secret_decrypt(blob_b64: *const c_char, result: *mut ScResult) -> crate::error::ScValue {
    secret_value_call(blob_b64, result, |text| {
        let plain = crate::secret::decrypt(&text)?;
        Ok(serde_json::json!({ "plain": plain.as_str() }))
    })
}

/// 导出：书签 JSON + 口令 → {"file":"base64"}（文件头自描述 KDF 参数）
#[unsafe(no_mangle)]
pub extern "C" fn sc_secret_export(bookmarks_json: *const c_char, passphrase: *const c_char, result: *mut ScResult) -> crate::error::ScValue {
    let (value, res) = guard_opt(|| -> Result<crate::error::ScValue, ScError> {
        if result.is_null() {
            return Err(ScError::new(codes::INVALID_ARG, "result 为空指针"));
        }
        let json = parse_cstr(bookmarks_json, "bookmarks_json")?;
        let pass = parse_cstr(passphrase, "passphrase")?;
        let file = crate::secret::export(&json, &pass)?;
        Ok(crate::error::ScValue::from_json(
            serde_json::json!({ "file": file }).to_string(),
        ))
    });
    if !result.is_null() {
        // 安全：result 出参由调用方分配，此处写入
        unsafe { *result = res };
    }
    value.unwrap_or_else(crate::error::ScValue::null)
}

/// 导入：文件 base64 + 口令 → {"json":"书签JSON（含明文密码）"}
#[unsafe(no_mangle)]
pub extern "C" fn sc_secret_import(file_b64: *const c_char, passphrase: *const c_char, result: *mut ScResult) -> crate::error::ScValue {
    let (value, res) = guard_opt(|| -> Result<crate::error::ScValue, ScError> {
        if result.is_null() {
            return Err(ScError::new(codes::INVALID_ARG, "result 为空指针"));
        }
        let file = parse_cstr(file_b64, "file_b64")?;
        let pass = parse_cstr(passphrase, "passphrase")?;
        let json = crate::secret::import(&file, &pass)?;
        Ok(crate::error::ScValue::from_json(
            serde_json::json!({ "json": json.as_str() }).to_string(),
        ))
    });
    if !result.is_null() {
        // 安全：result 出参由调用方分配，此处写入
        unsafe { *result = res };
    }
    value.unwrap_or_else(crate::error::ScValue::null)
}

/// 凭据域单入参调用模板（文本入 → json 出）
fn secret_value_call(
    input: *const c_char,
    result: *mut ScResult,
    f: impl Fn(String) -> Result<serde_json::Value, ScError>,
) -> crate::error::ScValue {
    let (value, res) = guard_opt(|| -> Result<crate::error::ScValue, ScError> {
        if result.is_null() {
            return Err(ScError::new(codes::INVALID_ARG, "result 为空指针"));
        }
        let text = parse_cstr(input, "input")?;
        let out = f(text)?;
        Ok(crate::error::ScValue::from_json(out.to_string()))
    });
    if !result.is_null() {
        // 安全：result 出参由调用方分配，此处写入
        unsafe { *result = res };
    }
    value.unwrap_or_else(crate::error::ScValue::null)
}

/// CSTR 解析小工具（凭据域）
fn parse_cstr(ptr: *const c_char, name: &str) -> Result<String, ScError> {
    if ptr.is_null() {
        return Err(ScError::new(codes::INVALID_ARG, format!("{name} 为空指针")));
    }
    // 安全：ptr 指向调用方持有的 NUL 结尾文本，仅在此处读取
    unsafe { std::ffi::CStr::from_ptr(ptr) }
        .to_str()
        .map(|s| s.to_string())
        .map_err(|_| ScError::new(codes::INVALID_ARG, format!("{name} 非 UTF-8")))
}
