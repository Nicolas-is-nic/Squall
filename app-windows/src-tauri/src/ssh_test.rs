//! Windows 端 SSH 连接测试宿主。
//!
//! 每个测试请求按窗口与请求标识登记，装配前即可取消；配置装配在阻塞线程执行，
//! 核心回调把完整 v5 JSON 信封经专用 Channel 送回表单。测试不进入 SessionHub、
//! 书签存储、最近连接或正式会话日志。

use crate::store::Bookmark;
use crate::store::Store;
use crate::store::TestConfigError;
use squall_core::error::codes;
use squall_core::error::ScError;
use squall_core::ssh_test::{SensitiveString, SshTest};
use std::collections::HashMap;
use std::sync::atomic::AtomicBool;
use std::sync::atomic::Ordering;
use std::sync::Arc;
use std::sync::Mutex;
use tauri::ipc::Channel;


/// 测试回调载荷：完整 v5 JSON 信封。
pub type TestCallback = Box<dyn Fn(serde_json::Value) + Send + Sync + 'static>;

type CoreRequest = Arc<dyn TestRequest>;
type CoreStarter =
    Arc<dyn Fn(String, &str, TestCallback) -> Result<CoreRequest, ScError> + Send + Sync>;
type TestAssembler =
    Arc<dyn Fn(&Bookmark, &str) -> Result<String, TestConfigError> + Send + Sync>;

/// 核心测试请求的最小宿主视图（生产为 `SshTest`，测试可替换）。
trait TestRequest: Send + Sync {
    fn confirm_host_key(&self, prompt_id: u64, accept: bool) -> Result<(), ScError>;
    fn answer(&self, prompt_id: u64, answers: Vec<String>) -> Result<(), ScError>;
    fn close(&self);
}

struct CoreTestRequest(Arc<SshTest>);

impl TestRequest for CoreTestRequest {
    fn confirm_host_key(&self, prompt_id: u64, accept: bool) -> Result<(), ScError> {
        self.0.confirm_host_key(prompt_id, accept)
    }

    fn answer(&self, prompt_id: u64, answers: Vec<String>) -> Result<(), ScError> {
        self.0.answer(prompt_id, answers)
    }

    fn close(&self) {
        self.0.close();
    }
}

fn core_starter() -> CoreStarter {
    Arc::new(|request_id: String, cfg_json: &str, callback: TestCallback| {
        let request = SshTest::start(request_id, cfg_json, callback)?;
        Ok(Arc::new(CoreTestRequest(request)) as CoreRequest)
    })
}

struct TestEntry {
    state: Mutex<EntryState>,
    silenced: AtomicBool,
}

#[derive(Default)]
struct EntryState {
    canceled: bool,
    core: Option<CoreRequest>,
}

impl TestEntry {
    fn new() -> Self {
        Self {
            state: Mutex::new(EntryState::default()),
            silenced: AtomicBool::new(false),
        }
    }

    fn is_canceled(&self) -> bool {
        self.silenced.load(Ordering::Acquire) || self.state.lock().unwrap().canceled
    }

    /// 幂等释放：先使请求失效并解除登记，再关闭核心请求（等待回调静默）。
    fn shutdown(&self) {
        self.silenced.store(true, Ordering::Release);
        let core = {
            let mut state = self.state.lock().unwrap();
            state.canceled = true;
            state.core.take()
        };
        if let Some(core) = core {
            core.close();
        }
    }
}

/// 测试请求注册表：键为（窗口标识，请求标识）。
pub struct SshTestHub {
    inner: Mutex<HashMap<(String, String), Arc<TestEntry>>>,
    starter: CoreStarter,
    assembly: TestAssembler,
}

impl SshTestHub {
    pub fn new(store: Arc<Store>) -> Self {
        let assembly_store = Arc::clone(&store);
        Self {
            inner: Mutex::new(HashMap::new()),
            starter: core_starter(),
            assembly: Arc::new(move |bookmark, password| {
                assembly_store.test_ssh_cfg_json(bookmark, password)
            }),
        }
    }

    /// 发起测试：登记请求后在阻塞线程装配配置，再交给核心异步建连。
    /// 装配失败通过测试结果通知。主动关闭后不再回传。
    pub async fn start(
        self: &Arc<Self>,
        window: &str,
        request_id: String,
        bookmark: Bookmark,
        password: String,
        channel: Channel<serde_json::Value>,
    ) -> Result<(), ScError> {
        let password = SensitiveString::new(password);
        let started = std::time::Instant::now();
        if request_id.trim().is_empty() {
            return Err(ScError::new(codes::INVALID_ARG, "请求标识为空"));
        }
        let entry = self.register(window, &request_id)?;
        let hub = Arc::clone(self);
        let window_owned = window.to_string();
        let request_owned = request_id;
        let assembly = Arc::clone(&self.assembly);
        let entry_for_assemble = Arc::clone(&entry);
        let outcome = tauri::async_runtime::spawn_blocking(move || {
            if entry_for_assemble.is_canceled() {
                return Assembled::Canceled;
            }
            match assembly(&bookmark, &password) {
                Ok(cfg) => Assembled::Ready(SensitiveString::new(cfg)),
                Err(err) => Assembled::Failed(err),
            }
        })
        .await
        .unwrap_or(Assembled::Failed(TestConfigError {
            code: codes::PANIC,
            kind: "other",
            role: "target",
            hop_index: None,
            host: None,
            port: None,
            auth_method: None,
            key_reason: None,
            detail: Some("连接失败"),
        }));

        match outcome {
            Assembled::Canceled => Ok(()),
            Assembled::Failed(err) => {
                self.deliver_assembly_failure(&window_owned, &request_owned, &entry, &channel, &err);
                Ok(())
            }
            Assembled::Ready(cfg_json) => {
                let prepare_ms = started.elapsed().as_millis() as u64;
                let callback = make_callback(
                    &hub, &window_owned, &request_owned, &entry, channel.clone(), prepare_ms,
                );
                let mut state = entry.state.lock().unwrap();
                if state.canceled {
                    return Ok(());
                }
                match (self.starter)(request_owned.clone(), &cfg_json, callback) {
                    Ok(request) => {
                        state.core = Some(request);
                        Ok(())
                    }
                    Err(err) => {
                        state.canceled = true;
                        let failure = TestConfigError {
                            code: err.code,
                            kind: if matches!(err.code, codes::INVALID_ARG | codes::INVALID_CONFIG) {
                                "invalid_config"
                            } else {
                                "other"
                            },
                            role: "target",
                            hop_index: None,
                            host: None,
                            port: None,
                            auth_method: None,
                            key_reason: None,
                            detail: Some(if matches!(err.code, codes::INVALID_ARG | codes::INVALID_CONFIG) {
                                "连接配置无效"
                            } else {
                                "连接失败"
                            }),
                        };
                        let _ = channel.send(assembly_failure_envelope(&request_owned, &failure));
                        self.remove_entry(&window_owned, &request_owned, &entry);
                        drop(state);
                        Ok(())
                    }
                }
            }
        }
    }

    /// 仅本次信任或拒绝主机指纹；提示由核心按请求与轮次原子校验。
    pub fn confirm_host_key(
        &self,
        window: &str,
        request_id: &str,
        prompt_id: u64,
        accept: bool,
    ) -> Result<(), ScError> {
        self.active(window, request_id)?
            .confirm_host_key(prompt_id, accept)
    }

    /// 提交交互认证回答；提示由核心按请求、轮次与数量原子校验。
    pub fn answer(
        &self,
        window: &str,
        request_id: &str,
        prompt_id: u64,
        answers: Vec<String>,
    ) -> Result<(), ScError> {
        self.active(window, request_id)?.answer(prompt_id, answers)
    }

    /// 停止测试（幂等）：先撤销登记再关闭核心请求，等待回调静默后返回。
    pub fn close(&self, window: &str, request_id: &str) -> Result<(), ScError> {
        let key = (window.to_string(), request_id.to_string());
        let entry = self.inner.lock().unwrap().remove(&key);
        if let Some(entry) = entry {
            entry.shutdown();
        }
        Ok(())
    }

    /// 窗口关闭时释放该窗口的全部测试请求。
    pub fn close_window(&self, window: &str) {
        let entries: Vec<Arc<TestEntry>> = {
            let mut map = self.inner.lock().unwrap();
            let keys: Vec<(String, String)> = map
                .keys()
                .filter(|(entry_window, _)| entry_window == window)
                .cloned()
                .collect();
            keys.into_iter().filter_map(|key| map.remove(&key)).collect()
        };
        for entry in entries {
            entry.shutdown();
        }
    }

    fn register(&self, window: &str, request_id: &str) -> Result<Arc<TestEntry>, ScError> {
        let mut map = self.inner.lock().unwrap();
        let key = (window.to_string(), request_id.to_string());
        if map.contains_key(&key) {
            return Err(ScError::new(codes::INVALID_ARG, "测试请求标识重复"));
        }
        let entry = Arc::new(TestEntry::new());
        map.insert(key, Arc::clone(&entry));
        Ok(entry)
    }

    fn active(&self, window: &str, request_id: &str) -> Result<CoreRequest, ScError> {
        let key = (window.to_string(), request_id.to_string());
        let entry = self
            .inner
            .lock()
            .unwrap()
            .get(&key)
            .cloned()
            .ok_or_else(|| ScError::new(codes::ANSWER_WITHOUT_PROMPT, "测试请求不存在或已结束"))?;
        let core = entry.state.lock().unwrap().core.clone();
        core.ok_or_else(|| {
            ScError::new(codes::ANSWER_WITHOUT_PROMPT, "测试尚未就绪，没有匹配的提示")
        })
    }

    fn remove_entry(&self, window: &str, request_id: &str, entry: &Arc<TestEntry>) {
        let key = (window.to_string(), request_id.to_string());
        let mut map = self.inner.lock().unwrap();
        if map.get(&key).is_some_and(|current| Arc::ptr_eq(current, entry)) {
            map.remove(&key);
        }
    }

    /// 装配失败结果：先改失效再发送，保证并发关闭返回后不再派发。
    fn deliver_assembly_failure(
        &self,
        window: &str,
        request_id: &str,
        entry: &Arc<TestEntry>,
        channel: &Channel<serde_json::Value>,
        err: &TestConfigError,
    ) {
        let mut state = entry.state.lock().unwrap();
        if state.canceled {
            return;
        }
        state.canceled = true;
        let _ = channel.send(assembly_failure_envelope(request_id, err));
        self.remove_entry(window, request_id, entry);
        drop(state);
    }

    /// 核心派发唯一结果后在回调外释放请求。
    fn release_after_result(&self, window: &str, request_id: &str, entry: &Arc<TestEntry>) {
        let key = (window.to_string(), request_id.to_string());
        let removed = {
            let mut map = self.inner.lock().unwrap();
            if map.get(&key).is_some_and(|current| Arc::ptr_eq(current, entry)) {
                map.remove(&key)
            } else {
                None
            }
        };
        if let Some(entry) = removed {
            entry.shutdown();
        }
    }

    #[cfg(test)]
    fn with_starter(mut self, starter: CoreStarter) -> Self {
        self.starter = starter;
        self
    }

    #[cfg(test)]
    fn with_assembly(mut self, assembly: TestAssembler) -> Self {
        self.assembly = assembly;
        self
    }

    #[cfg(test)]
    fn active_count(&self) -> usize {
        self.inner.lock().unwrap().len()
    }
}

enum Assembled {
    Canceled,
    Failed(TestConfigError),
    Ready(SensitiveString),
}

fn make_callback(
    hub: &Arc<SshTestHub>,
    window: &str,
    request_id: &str,
    entry: &Arc<TestEntry>,
    channel: Channel<serde_json::Value>,
    prepare_ms: u64,
) -> TestCallback {
    let hub_weak = Arc::downgrade(hub);
    let entry_owned = Arc::clone(entry);
    let window_owned = window.to_string();
    let request_owned = request_id.to_string();
    Box::new(move |mut event: serde_json::Value| {
        if entry_owned.silenced.load(Ordering::Acquire) {
            return;
        }
        let is_result =
            event.get("type").and_then(|item| item.as_str()) == Some("ssh_test_result");
        if is_result {
            if let Some(ms) = event["payload"]["elapsed_ms"].as_u64() {
                event["payload"]["elapsed_ms"] = ms.saturating_add(prepare_ms).into();
            }
        }
        let disconnected = channel.send(event).is_err();
        if is_result || disconnected {
            if let Some(hub) = hub_weak.upgrade() {
                let entry_for_release = Arc::clone(&entry_owned);
                let window_for_release = window_owned.clone();
                let request_for_release = request_owned.clone();
                tauri::async_runtime::spawn_blocking(move || {
                    hub.release_after_result(&window_for_release, &request_for_release, &entry_for_release);
                });
            }
        }
    })
}

/// 本地装配失败结果：与核心测试结果同信封、同诊断对象，节点字段平铺在 payload。
fn assembly_failure_envelope(request_id: &str, err: &TestConfigError) -> serde_json::Value {
    let mut payload = serde_json::Map::new();
    payload.insert("request_id".into(), serde_json::json!(request_id));
    payload.insert("ok".into(), serde_json::json!(false));
    payload.insert("stage".into(), serde_json::json!("config"));
    payload.insert("prompt_id".into(), serde_json::json!(0));
    payload.insert("role".into(), serde_json::json!(err.role));
    if let Some(index) = err.hop_index {
        payload.insert("hop_index".into(), serde_json::json!(index));
    }
    if let Some(host) = err.host.as_deref().filter(|host| !host.is_empty()) {
        payload.insert("host".into(), serde_json::json!(host));
    }
    if let Some(port) = err.port {
        payload.insert("port".into(), serde_json::json!(port));
    }
    payload.insert("diagnostic".into(), err.diagnostic_json());
    squall_core::diagnostic::event_envelope("ssh_test_result", serde_json::Value::Object(payload))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::sync::atomic::AtomicUsize;
    use std::sync::mpsc;
    use std::time::Duration;
    use std::time::Instant;
    use tauri::ipc::InvokeResponseBody;

    struct TestDir(std::path::PathBuf);

    impl Drop for TestDir {
        fn drop(&mut self) {
            fs::remove_dir_all(&self.0).unwrap();
        }
    }

    fn temp_store(tag: &str) -> (TestDir, Arc<Store>) {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        let dir = std::env::current_dir()
            .unwrap()
            .join("target")
            .join("ssh-test-hub")
            .join(format!("{tag}-{}-{nanos}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        fs::write(dir.join("device-id"), "fixture-device").unwrap();
        (TestDir(dir.clone()), Arc::new(Store::open(dir)))
    }

    fn target_bookmark(host: &str) -> Bookmark {
        Bookmark {
            id: String::new(),
            title: host.to_string(),
            host: host.to_string(),
            port: 22,
            username: "root".into(),
            auth_kind: "agent".into(),
            key_path: None,
            category: String::new(),
            tags: Vec::new(),
            hops: Vec::new(),
            proxy: String::new(),
            keepalive_interval: None,
            created_at: 0.0,
            last_connected_at: None,
            secret: None,
            has_password: false,
        }
    }

    fn test_channel() -> (Arc<Mutex<Vec<serde_json::Value>>>, Channel<serde_json::Value>) {
        let events = Arc::new(Mutex::new(Vec::new()));
        let sink = Arc::clone(&events);
        let channel = Channel::new(move |body: InvokeResponseBody| {
            if let InvokeResponseBody::Json(text) = body {
                let value: serde_json::Value = serde_json::from_str(&text).unwrap();
                sink.lock().unwrap().push(value);
            }
            Ok(())
        });
        (events, channel)
    }

    #[derive(Default)]
    struct FakeCore {
        confirms: Mutex<Vec<(u64, bool)>>,
        answers: Mutex<Vec<(u64, Vec<String>)>>,
        closes: AtomicUsize,
    }

    impl TestRequest for FakeCore {
        fn confirm_host_key(&self, prompt_id: u64, accept: bool) -> Result<(), ScError> {
            self.confirms.lock().unwrap().push((prompt_id, accept));
            Ok(())
        }

        fn answer(&self, prompt_id: u64, answers: Vec<String>) -> Result<(), ScError> {
            self.answers.lock().unwrap().push((prompt_id, answers));
            Ok(())
        }

        fn close(&self) {
            self.closes.fetch_add(1, Ordering::SeqCst);
        }
    }

    /// 可记录调用、可选在 start 内同步派发早到事件、并可保留回调供测试触发结果的替身核心。
    fn recording_starter(
        cores: Arc<Mutex<Vec<Arc<FakeCore>>>>,
        configs: Arc<Mutex<Vec<String>>>,
        early_event: Option<serde_json::Value>,
        keep_callback: Option<Arc<Mutex<Option<TestCallback>>>>,
    ) -> CoreStarter {
        Arc::new(
            move |_request_id: String, cfg_json: &str, callback: TestCallback| {
                configs.lock().unwrap().push(cfg_json.to_string());
                let core = Arc::new(FakeCore::default());
                cores.lock().unwrap().push(Arc::clone(&core));
                if let Some(event) = early_event.clone() {
                    callback(event);
                }
                if let Some(slot) = &keep_callback {
                    *slot.lock().unwrap() = Some(callback);
                }
                Ok(core as CoreRequest)
            },
        )
    }

    fn wait_until(mut check: impl FnMut() -> bool) {
        let deadline = Instant::now() + Duration::from_secs(3);
        while Instant::now() < deadline {
            if check() {
                return;
            }
            std::thread::sleep(Duration::from_millis(5));
        }
        panic!("等待宿主释放测试请求超时");
    }

    #[test]
    fn 装配失败通过结果信封返回并清理请求() {
        let (_dir, store) = temp_store("assembly-fail");
        let hub = Arc::new(SshTestHub::new(store));
        let (events, channel) = test_channel();
        let bookmark = target_bookmark(""); // 主机为空：本地配置错误
        tauri::async_runtime::block_on(hub.start(
            "main",
            "req-empty-host".into(),
            bookmark,
            String::new(),
            channel,
        ))
        .unwrap();
        let events = events.lock().unwrap();
        assert_eq!(events.len(), 1);
        let envelope = &events[0];
        assert_eq!(envelope["ver"], 5);
        assert_eq!(envelope["type"], "ssh_test_result");
        let payload = &envelope["payload"];
        assert_eq!(payload["request_id"], "req-empty-host");
        assert_eq!(payload["ok"], false);
        assert_eq!(payload["stage"], "config");
        assert_eq!(payload["role"], "target");
        assert_eq!(payload["diagnostic"]["code"], codes::INVALID_CONFIG);
        assert_eq!(payload["diagnostic"]["kind"], "invalid_config");
        assert_eq!(payload["diagnostic"]["stage"], "config");
        assert_eq!(payload["diagnostic"]["role"], "target");
        assert_eq!(payload["diagnostic"]["detail"], "主机不能为空");
        assert_eq!(hub.active_count(), 0);
    }

    #[test]
    fn 嵌套跳板凭据读取失败在拨号前定位跳数() {
        let (_dir, store) = temp_store("hop-credential");
        // 直接写入嵌套跳板：inner 保存了无法解密的密文（28 字节全零 base64）。
        let mut inner = target_bookmark("inner.example");
        inner.id = "hop-inner".into();
        inner.auth_kind = "password".into();
        inner.secret = Some("AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA==".into());
        let mut outer = target_bookmark("outer.example");
        outer.id = "hop-outer".into();
        outer.auth_kind = "agent".into();
        outer.hops = vec![inner.id.clone()];
        store.push_raw_bookmark(inner);
        store.push_raw_bookmark(outer);

        let configs = Arc::new(Mutex::new(Vec::new()));
        let cores = Arc::new(Mutex::new(Vec::new()));
        let hub = Arc::new(
            SshTestHub::new(Arc::clone(&store))
                .with_starter(recording_starter(cores.clone(), configs.clone(), None, None)),
        );
        let (events, channel) = test_channel();
        let mut target = target_bookmark("target.example");
        target.hops = vec!["hop-outer".into()];
        tauri::async_runtime::block_on(hub.start(
            "main",
            "req-hop-cred".into(),
            target,
            String::new(),
            channel,
        ))
        .unwrap();

        // 展开顺序为 inner、outer：凭据错误必须指向实际第 1 跳。
        let events = events.lock().unwrap();
        assert_eq!(events.len(), 1);
        let payload = &events[0]["payload"];
        assert_eq!(payload["ok"], false);
        assert_eq!(payload["role"], "hop");
        assert_eq!(payload["hop_index"], 1);
        assert_eq!(payload["host"], "inner.example");
        assert_eq!(payload["diagnostic"]["role"], "hop");
        assert_eq!(payload["diagnostic"]["hop_index"], 1);
        assert_eq!(payload["diagnostic"]["host"], "inner.example");
        assert_eq!(payload["diagnostic"]["auth_method"], "password");
        assert_eq!(payload["diagnostic"]["kind"], "credential_read");
        assert!(matches!(
            payload["diagnostic"]["code"].as_i64(),
            Some(7001) | Some(7002)
        ));
        assert!(configs.lock().unwrap().is_empty());
        assert!(cores.lock().unwrap().is_empty());
        assert_eq!(hub.active_count(), 0);
    }

    #[test]
    fn 关闭早于装配完成时不拨号且不派发事件() {
        let (_dir, store) = temp_store("cancel-early");
        let (entered_tx, entered_rx) = mpsc::channel::<()>();
        let (release_tx, release_rx) = mpsc::channel::<()>();
        let release_rx = Arc::new(Mutex::new(release_rx));
        let configs = Arc::new(Mutex::new(Vec::new()));
        let cores = Arc::new(Mutex::new(Vec::new()));
        let hub = Arc::new(
            SshTestHub::new(store)
                .with_starter(recording_starter(cores.clone(), configs.clone(), None, None))
                .with_assembly(Arc::new(move |_bookmark, _password| {
                    let _ = entered_tx.send(());
                    let _ = release_rx.lock().unwrap().recv();
                    Ok("{\"kind\":\"ssh\"}".into())
                })),
        );
        let (events, channel) = test_channel();
        let task = tauri::async_runtime::spawn({
            let hub = Arc::clone(&hub);
            async move {
                hub.start(
                    "main",
                    "req-cancel".into(),
                    target_bookmark("127.0.0.1"),
                    String::new(),
                    channel,
                )
                .await
            }
        });
        entered_rx.recv().unwrap();
        hub.close("main", "req-cancel").unwrap();
        release_tx.send(()).unwrap();
        tauri::async_runtime::block_on(task).unwrap().unwrap();
        assert!(configs.lock().unwrap().is_empty());
        assert!(cores.lock().unwrap().is_empty());
        assert!(events.lock().unwrap().is_empty());
        assert_eq!(hub.active_count(), 0);
    }

    #[test]
    fn 提示与应答按窗口和请求匹配并转发核心() {
        let (_dir, store) = temp_store("prompt-window");
        let cores = Arc::new(Mutex::new(Vec::new()));
        let configs = Arc::new(Mutex::new(Vec::new()));
        let prompt = serde_json::json!({
            "ver": 5,
            "type": "host_key_prompt",
            "payload": {
                "request_id": "req-prompt",
                "prompt_id": 1,
                "role": "target",
                "host": "127.0.0.1",
                "port": 22,
                "key_type": "ssh-ed25519",
                "fingerprint": "SHA256:fixture",
                "known_kind": "unknown"
            }
        });
        let hub = Arc::new(
            SshTestHub::new(store)
                .with_starter(recording_starter(cores.clone(), configs, Some(prompt), None)),
        );
        let (events, channel) = test_channel();
        tauri::async_runtime::block_on(hub.start(
            "main",
            "req-prompt".into(),
            target_bookmark("127.0.0.1"),
            String::new(),
            channel,
        ))
        .unwrap();
        // 早到提示按序进入专用通道
        {
            let events = events.lock().unwrap();
            assert_eq!(events.len(), 1);
            assert_eq!(events[0]["type"], "host_key_prompt");
            assert_eq!(events[0]["payload"]["request_id"], "req-prompt");
            assert_eq!(events[0]["payload"]["prompt_id"], 1);
        }
        let core = Arc::clone(&cores.lock().unwrap()[0]);

        // 其他窗口与未知请求不能应答或消费提示
        assert_eq!(
            hub.confirm_host_key("other", "req-prompt", 1, true)
                .unwrap_err()
                .code,
            codes::ANSWER_WITHOUT_PROMPT
        );
        assert!(core.confirms.lock().unwrap().is_empty());
        assert_eq!(
            hub.answer("main", "req-missing", 1, vec!["x".into()])
                .unwrap_err()
                .code,
            codes::ANSWER_WITHOUT_PROMPT
        );

        hub.confirm_host_key("main", "req-prompt", 1, true).unwrap();
        assert_eq!(*core.confirms.lock().unwrap(), [(1, true)]);
        hub.answer("main", "req-prompt", 2, vec!["otp".into()])
            .unwrap();
        hub.answer("main", "req-prompt", 3, Vec::new()).unwrap();
        assert_eq!(
            *core.answers.lock().unwrap(),
            [(2, vec!["otp".to_string()]), (3, Vec::new())]
        );

        // 停止幂等，关闭后不再接受应答
        hub.close("main", "req-prompt").unwrap();
        hub.close("main", "req-prompt").unwrap();
        assert_eq!(core.closes.load(Ordering::SeqCst), 1);
        assert_eq!(hub.active_count(), 0);
        assert_eq!(
            hub.answer("main", "req-prompt", 4, vec!["late".into()])
                .unwrap_err()
                .code,
            codes::ANSWER_WITHOUT_PROMPT
        );
    }

    #[test]
    fn 重复请求标识与跨窗口隔离() {
        let (_dir, store) = temp_store("duplicate");
        let cores = Arc::new(Mutex::new(Vec::new()));
        let configs = Arc::new(Mutex::new(Vec::new()));
        let hub = Arc::new(
            SshTestHub::new(store)
                .with_starter(recording_starter(cores.clone(), configs, None, None)),
        );
        let (_, channel) = test_channel();
        tauri::async_runtime::block_on(hub.start(
            "main",
            "req-same".into(),
            target_bookmark("127.0.0.1"),
            String::new(),
            channel.clone(),
        ))
        .unwrap();
        // 同窗口重复请求标识直接拒绝，不覆盖原请求
        let err = tauri::async_runtime::block_on(hub.start(
            "main",
            "req-same".into(),
            target_bookmark("127.0.0.1"),
            String::new(),
            channel.clone(),
        ))
        .unwrap_err();
        assert_eq!(err.code, codes::INVALID_ARG);
        assert_eq!(hub.active_count(), 1);

        // 另一窗口可用同一请求标识，提示与关闭互相隔离
        tauri::async_runtime::block_on(hub.start(
            "other",
            "req-same".into(),
            target_bookmark("127.0.0.1"),
            String::new(),
            channel,
        ))
        .unwrap();
        assert_eq!(hub.active_count(), 2);
        hub.confirm_host_key("main", "req-same", 5, false).unwrap();
        let cores = cores.lock().unwrap();
        assert_eq!(*cores[0].confirms.lock().unwrap(), [(5, false)]);
        assert!(cores[1].confirms.lock().unwrap().is_empty());

        hub.close_window("main");
        assert_eq!(cores[0].closes.load(Ordering::SeqCst), 1);
        assert_eq!(cores[1].closes.load(Ordering::SeqCst), 0);
        assert_eq!(hub.active_count(), 1);
        hub.confirm_host_key("other", "req-same", 6, true).unwrap();
        assert_eq!(*cores[1].confirms.lock().unwrap(), [(6, true)]);

        hub.close_window("other");
        assert_eq!(cores[1].closes.load(Ordering::SeqCst), 1);
        assert_eq!(hub.active_count(), 0);
        hub.close_window("missing");
        assert_eq!(hub.active_count(), 0);
    }

    #[test]
    fn 结果派发后自动释放且重复结果静默() {
        let (_dir, store) = temp_store("release-result");
        let cores = Arc::new(Mutex::new(Vec::new()));
        let configs = Arc::new(Mutex::new(Vec::new()));
        let callback_slot = Arc::new(Mutex::new(None));
        let hub = Arc::new(
            SshTestHub::new(store).with_starter(recording_starter(
                cores.clone(),
                configs,
                None,
                Some(Arc::clone(&callback_slot)),
            )),
        );
        let (events, channel) = test_channel();
        tauri::async_runtime::block_on(hub.start(
            "main",
            "req-result".into(),
            target_bookmark("127.0.0.1"),
            String::new(),
            channel,
        ))
        .unwrap();
        assert_eq!(hub.active_count(), 1);
        let core = Arc::clone(&cores.lock().unwrap()[0]);
        let callback = callback_slot.lock().unwrap().take().unwrap();

        callback(serde_json::json!({
            "ver": 5,
            "type": "ssh_test_result",
            "payload": { "request_id": "req-result", "ok": true, "elapsed_ms": 12 }
        }));
        wait_until(|| hub.active_count() == 0 && core.closes.load(Ordering::SeqCst) == 1);
        // 结果送达后回调静默，重复结果不会再次投递
        callback(serde_json::json!({
            "ver": 5,
            "type": "ssh_test_result",
            "payload": { "request_id": "req-result", "ok": true, "elapsed_ms": 99 }
        }));
        let events = events.lock().unwrap();
        assert_eq!(events.len(), 1);
        assert_eq!(events[0]["payload"]["ok"], true);
        assert!(events[0]["payload"]["elapsed_ms"].as_u64().unwrap() >= 12);
        assert_eq!(
            hub.confirm_host_key("main", "req-result", 1, true)
                .unwrap_err()
                .code,
            codes::ANSWER_WITHOUT_PROMPT
        );
        std::thread::sleep(Duration::from_millis(20));
        assert_eq!(events.len(), 1);
    }

    #[test]
    fn 真实核心失败结果经专用通道回传并自动释放() {
        let (_dir, store) = temp_store("core-result");
        let hub = Arc::new(SshTestHub::new(store));
        let (events, channel) = test_channel();
        let mut target = target_bookmark("127.0.0.1");
        // 未监听的回环端口：本地连接被拒，不进入真实网络或认证
        target.port = 1;
        tauri::async_runtime::block_on(hub.start(
            "main",
            "req-core".into(),
            target,
            String::new(),
            channel,
        ))
        .unwrap();
        wait_until(|| !events.lock().unwrap().is_empty() && hub.active_count() == 0);
        let events = events.lock().unwrap();
        let last = events.last().unwrap();
        assert_eq!(last["ver"], 5);
        assert_eq!(last["type"], "ssh_test_result");
        let payload = &last["payload"];
        assert_eq!(payload["request_id"], "req-core");
        assert_eq!(payload["ok"], false);
        assert_eq!(payload["role"], "target");
        assert_eq!(payload["host"], "127.0.0.1");
        assert_eq!(payload["port"], 1);
        assert_eq!(payload["diagnostic"]["role"], "target");
        assert_eq!(payload["diagnostic"]["host"], "127.0.0.1");
        assert_eq!(payload["diagnostic"]["port"], 1);
        assert!(matches!(
            payload["diagnostic"]["code"].as_i64(),
            Some(3001) | Some(3002)
        ));
        // 结果派发后请求自动释放，迟到应答返回 1004
        assert_eq!(
            hub.confirm_host_key("main", "req-core", 1, true)
                .unwrap_err()
                .code,
            codes::ANSWER_WITHOUT_PROMPT
        );
    }
}
