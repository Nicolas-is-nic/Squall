//! 独立 SSH 连接测试请求：完成目标身份认证即断开，不产生正式会话。
//!
//! 测试状态、提示和结果经调用方回调独立送达（完整第 5 版事件信封）；正式会话表、
//! 书签、凭据与 known_hosts 均不写入。`close` 同步幂等并等待回调静默，不调用 `block_on`。

use crate::diagnostic::NodeInfo;
use crate::diagnostic::Stage;
use crate::error::ScError;
use crate::error::codes;
use crate::session::SessionConfig;
use crate::ssh::CancelToken;
use crate::ssh::Flight;
use crate::ssh::connect_authenticated;
use crate::ssh::runtime;
use serde_json::Map;
use serde_json::Value;
use serde_json::json;
use std::sync::Arc;
use std::sync::Mutex;
use std::sync::atomic::AtomicBool;
use std::sync::atomic::AtomicUsize;
use std::sync::atomic::Ordering;
use std::time::Duration;
use std::time::Instant;
use tokio::sync::oneshot;
use tokio::sync::watch;

/// 供宿主在取消、装配失败及启动返回时清除明文参数。
pub type SensitiveString = zeroize::Zeroizing<String>;
/// 主机指纹提示的用户决策结果（供处理器区分拒绝、接受与停止/失效）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum HostKeyAnswer {
    Accept,
    Reject,
    Aborted,
}

/// 交互提示等待结果：停止/关闭与异常中断分开处理。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum AuthPromptError {
    Stopped,
    Interrupted,
}

#[derive(Default)]
struct Tracker {
    streams: AtomicUsize,
    handlers: AtomicUsize,
}

impl Tracker {
    fn release(&self, kind: GuardKind) {
        match kind {
            GuardKind::Stream => {
                self.streams.fetch_sub(1, Ordering::SeqCst);
            }
            GuardKind::Handler => {
                self.handlers.fetch_sub(1, Ordering::SeqCst);
            }
        }
    }

    fn is_empty(&self) -> bool {
        self.streams.load(Ordering::SeqCst) == 0 && self.handlers.load(Ordering::SeqCst) == 0
    }
}

#[derive(Clone, Copy)]
enum GuardKind {
    Stream,
    Handler,
}

/// 每段流与处理器释放监测：析构时归零，用于验证驱动退出与传输关闭。
pub(crate) struct ResourceGuard {
    tracker: Arc<Tracker>,
    kind: GuardKind,
}

impl Drop for ResourceGuard {
    fn drop(&mut self) {
        self.tracker.release(self.kind);
    }
}

#[derive(Default)]
struct PromptState {
    closed: bool,
    next_prompt_id: u64,
    last_prompt_id: u64,
    current: Option<PendingPrompt>,
}

struct PendingPrompt {
    prompt_id: u64,
    kind: PromptKind,
    waiter: PromptWaiter,
}

enum PromptKind {
    HostKey,
    Auth { expected: usize },
}

enum PromptWaiter {
    HostKey(oneshot::Sender<bool>),
    Auth(oneshot::Sender<Vec<String>>),
}

#[derive(Default)]
struct ProgressState {
    last_stage: Option<Stage>,
}

pub(crate) struct TestFlight {
    request_id: String,
    started: Instant,
    callback: Box<dyn Fn(Value) + Send + Sync>,
    callbacks: Mutex<()>,
    callbacks_stopped: AtomicBool,
    closed: AtomicBool,
    stopping: watch::Sender<bool>,
    prompting: watch::Sender<bool>,
    cancel: CancelToken,
    prompts: Mutex<PromptState>,
    progress: Mutex<ProgressState>,
    tracker: Arc<Tracker>,
    result_sent: AtomicBool,
    worker_done: AtomicBool,
}

/// 一次 SSH 连接测试请求。宿主按请求标识持有并调用应答/关闭方法。
pub struct SshTest {
    inner: Arc<TestFlight>,
}

impl SshTest {
    /// 受理测试请求并异步开始建连；配置解析/基础校验错误同步返回。
    pub fn start(
        request_id: String,
        cfg_json: &str,
        callback: impl Fn(Value) + Send + Sync + 'static,
    ) -> Result<Arc<SshTest>, ScError> {
        let cfg: SessionConfig = serde_json::from_str(cfg_json)
            .map_err(|_| ScError::new(codes::INVALID_CONFIG, "SSH 测试配置解析失败"))?;
        validate_config(&cfg)?;
        let started = Instant::now();
        let inner = Arc::new(TestFlight::new(request_id, Box::new(callback), started));
        let request = Arc::new(SshTest {
            inner: Arc::clone(&inner),
        });
        let worker_inner = Arc::clone(&inner);
        runtime().spawn(async move {
            run_test(worker_inner, cfg).await;
        });
        Ok(request)
    }

    /// 只允许本次信任或拒绝当前主机指纹；按请求内 prompt_id 与类型原子匹配。
    pub fn confirm_host_key(&self, prompt_id: u64, accept: bool) -> Result<(), ScError> {
        self.inner.confirm_host_key(prompt_id, accept)
    }

    /// 提交当前交互提示的回答；数量必须与问题数一致，早到/过期/重复提交不消费当前提示。
    pub fn answer(&self, prompt_id: u64, answers: Vec<String>) -> Result<(), ScError> {
        self.inner.answer(prompt_id, answers)
    }

    /// 停止/释放测试请求：幂等、同步等待回调静默；不阻塞调用线程等待后台任务。
    pub fn close(&self) {
        self.inner.close();
    }
}

impl Drop for SshTest {
    fn drop(&mut self) {
        self.inner.close();
    }
}

fn validate_config(cfg: &SessionConfig) -> Result<(), ScError> {
    if cfg.kind != "ssh" {
        return Err(ScError::new(
            codes::INVALID_CONFIG,
            "SSH 连接测试仅支持 kind=ssh",
        ));
    }
    let ssh = cfg
        .ssh
        .as_ref()
        .ok_or_else(|| ScError::new(codes::INVALID_CONFIG, "缺少 ssh 配置"))?;
    if ssh.host.trim().is_empty() {
        return Err(ScError::new(codes::INVALID_CONFIG, "主机不能为空"));
    }
    if ssh.port == Some(0) {
        return Err(ScError::new(
            codes::INVALID_CONFIG,
            "端口无效（需 1-65535）",
        ));
    }
    for (index, hop) in ssh.hops.iter().enumerate() {
        if hop.host.trim().is_empty() {
            return Err(ScError::new(
                codes::INVALID_CONFIG,
                format!("第 {} 跳主机不能为空", index + 1),
            ));
        }
        if hop.port == Some(0) {
            return Err(ScError::new(
                codes::INVALID_CONFIG,
                format!("第 {} 跳端口无效（需 1-65535）", index + 1),
            ));
        }
    }
    Ok(())
}

impl TestFlight {
    fn new(
        request_id: String,
        callback: Box<dyn Fn(Value) + Send + Sync>,
        started: Instant,
    ) -> Self {
        let (stopping, _) = watch::channel(false);
        let (prompting, _) = watch::channel(false);
        Self {
            request_id,
            started,
            callback,
            callbacks: Mutex::new(()),
            callbacks_stopped: AtomicBool::new(false),
            closed: AtomicBool::new(false),
            stopping,
            prompting,
            cancel: CancelToken::new(),
            prompts: Mutex::new(PromptState::default()),
            progress: Mutex::new(ProgressState::default()),
            tracker: Arc::new(Tracker::default()),
            result_sent: AtomicBool::new(false),
            worker_done: AtomicBool::new(false),
        }
    }

    pub(crate) fn is_stopped(&self) -> bool {
        self.closed.load(Ordering::SeqCst) || *self.stopping.borrow()
    }

    pub(crate) fn stopping_tx(&self) -> &watch::Sender<bool> {
        &self.stopping
    }

    pub(crate) fn prompting_tx(&self) -> &watch::Sender<bool> {
        &self.prompting
    }

    pub(crate) fn track_stream(&self) -> Arc<ResourceGuard> {
        self.tracker.streams.fetch_add(1, Ordering::SeqCst);
        Arc::new(ResourceGuard {
            tracker: Arc::clone(&self.tracker),
            kind: GuardKind::Stream,
        })
    }

    pub(crate) fn track_handler(&self) -> Arc<ResourceGuard> {
        self.tracker.handlers.fetch_add(1, Ordering::SeqCst);
        Arc::new(ResourceGuard {
            tracker: Arc::clone(&self.tracker),
            kind: GuardKind::Handler,
        })
    }

    fn last_prompt_id(&self) -> u64 {
        self.prompts
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .last_prompt_id
    }

    /// 统一投递测试事件：完整 v5 信封，payload 统一补齐 request_id 与当前 prompt_id。
    fn emit_event(&self, type_name: &str, mut payload: Map<String, Value>, prompt_id: Option<u64>) -> bool {
        let prompt_id = prompt_id.unwrap_or_else(|| self.last_prompt_id());
        payload
            .entry("request_id".to_string())
            .or_insert_with(|| json!(self.request_id));
        payload
            .entry("prompt_id".to_string())
            .or_insert_with(|| json!(prompt_id));
        let envelope =
            crate::diagnostic::event_envelope(type_name, Value::Object(payload));
        let _callback = self
            .callbacks
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        if self.callbacks_stopped.load(Ordering::SeqCst) {
            return false;
        }
        let callback = &self.callback;
        callback(envelope);
        true
    }

    pub(crate) fn emit_progress(&self, node: &NodeInfo, stage: Stage) {
        {
            let mut progress = self
                .progress
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            if progress.last_stage == Some(stage) {
                return;
            }
            progress.last_stage = Some(stage);
        }
        let mut payload = Map::new();
        node.write_payload(&mut payload, stage);
        let _ = self.emit_event("ssh_test_progress", payload, None);
    }

    fn emit_final(&self, payload: Map<String, Value>) -> bool {
        if self.result_sent.swap(true, Ordering::SeqCst) {
            return false;
        }
        self.emit_event("ssh_test_result", payload, None)
    }

    pub(crate) async fn ask_host_key(
        &self,
        node: &NodeInfo,
        known_kind: &'static str,
        key_type: &str,
        fingerprint: &str,
    ) -> HostKeyAnswer {
        if self.is_stopped() {
            return HostKeyAnswer::Aborted;
        }
        let (tx, rx) = oneshot::channel::<bool>();
        let prompt_id = {
            let mut prompts = self
                .prompts
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            if prompts.closed || self.is_stopped() {
                return HostKeyAnswer::Aborted;
            }
            prompts.next_prompt_id = prompts.next_prompt_id.saturating_add(1).max(1);
            let id = prompts.next_prompt_id;
            prompts.last_prompt_id = id;
            prompts.current = Some(PendingPrompt {
                prompt_id: id,
                kind: PromptKind::HostKey,
                waiter: PromptWaiter::HostKey(tx),
            });
            id
        };
        self.prompting.send_replace(true);
        let mut payload = Map::new();
        payload.insert("host".into(), json!(node.host));
        payload.insert("port".into(), json!(node.port));
        payload.insert("key_type".into(), json!(key_type));
        payload.insert("fingerprint".into(), json!(fingerprint));
        payload.insert("known_kind".into(), json!(known_kind));
        node.write_payload(&mut payload, Stage::HostKey);
        let _ = self.emit_event("host_key_prompt", payload, Some(prompt_id));
        let answer = rx.await;
        self.prompting.send_replace(false);
        self.clear_prompt_if(prompt_id);
        match answer {
            Ok(true) => HostKeyAnswer::Accept,
            Ok(false) => HostKeyAnswer::Reject,
            Err(_) => HostKeyAnswer::Aborted,
        }
    }

    pub(crate) async fn ask_auth_prompt(
        &self,
        node: &NodeInfo,
        name: &str,
        instruction: &str,
        prompts_json: Value,
        prefill: bool,
    ) -> Result<Vec<String>, AuthPromptError> {
        if self.is_stopped() {
            return Err(AuthPromptError::Stopped);
        }
        let expected = prompts_json
            .as_array()
            .map(|items| items.len())
            .unwrap_or(0);
        let (tx, rx) = oneshot::channel::<Vec<String>>();
        let prompt_id = {
            let mut prompts = self
                .prompts
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            if prompts.closed || self.is_stopped() {
                return Err(AuthPromptError::Stopped);
            }
            prompts.next_prompt_id = prompts.next_prompt_id.saturating_add(1).max(1);
            let id = prompts.next_prompt_id;
            prompts.last_prompt_id = id;
            prompts.current = Some(PendingPrompt {
                prompt_id: id,
                kind: PromptKind::Auth { expected },
                waiter: PromptWaiter::Auth(tx),
            });
            id
        };
        self.prompting.send_replace(true);
        let mut payload = Map::new();
        payload.insert("name".into(), json!(name));
        payload.insert("instruction".into(), json!(instruction));
        payload.insert("prompts".into(), prompts_json);
        payload.insert("prefill_password".into(), json!(prefill));
        node.write_payload(&mut payload, Stage::Auth);
        let _ = self.emit_event("auth_prompt", payload, Some(prompt_id));
        let answer = rx.await;
        self.prompting.send_replace(false);
        self.clear_prompt_if(prompt_id);
        match answer {
            Ok(answers) => Ok(answers),
            Err(_) if self.is_stopped() => Err(AuthPromptError::Stopped),
            Err(_) => Err(AuthPromptError::Interrupted),
        }
    }

    fn clear_prompt_if(&self, prompt_id: u64) {
        let mut prompts = self
            .prompts
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        if prompts
            .current
            .as_ref()
            .is_some_and(|pending| pending.prompt_id == prompt_id)
        {
            prompts.current.take();
        }
    }

    fn clear_prompt_after_failure(&self) {
        let waiter = {
            let mut prompts = self
                .prompts
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            prompts.current.take().map(|pending| pending.waiter)
        };
        self.prompting.send_replace(false);
        drop(waiter);
    }

    fn no_host_prompt() -> ScError {
        ScError::new(codes::ANSWER_WITHOUT_PROMPT, "当前无待确认的主机密钥")
    }

    fn no_auth_prompt() -> ScError {
        ScError::new(codes::ANSWER_WITHOUT_PROMPT, "当前无待应答的认证提示")
    }

    pub(crate) fn confirm_host_key(&self, prompt_id: u64, accept: bool) -> Result<(), ScError> {
        let waiter = {
            let mut prompts = self
                .prompts
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            if prompts.closed || self.closed.load(Ordering::SeqCst) {
                return Err(Self::no_host_prompt());
            }
            let matches = prompts.current.as_ref().is_some_and(|pending| {
                pending.prompt_id == prompt_id && matches!(pending.kind, PromptKind::HostKey)
            });
            if !matches {
                return Err(Self::no_host_prompt());
            }
            let Some(pending) = prompts.current.take() else {
                return Err(Self::no_host_prompt());
            };
            match pending.waiter {
                PromptWaiter::HostKey(tx) => tx,
                PromptWaiter::Auth(_) => return Err(Self::no_host_prompt()),
            }
        };
        self.prompting.send_replace(false);
        let _ = waiter.send(accept);
        Ok(())
    }

    pub(crate) fn answer(&self, prompt_id: u64, answers: Vec<String>) -> Result<(), ScError> {
        let waiter = {
            let mut prompts = self
                .prompts
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            if prompts.closed || self.closed.load(Ordering::SeqCst) {
                return Err(Self::no_auth_prompt());
            }
            let matches = prompts.current.as_ref().is_some_and(|pending| {
                pending.prompt_id == prompt_id && matches!(pending.kind, PromptKind::Auth { .. })
            });
            if !matches {
                return Err(Self::no_auth_prompt());
            }
            let expected = match prompts.current.as_ref().map(|pending| &pending.kind) {
                Some(PromptKind::Auth { expected }) => *expected,
                _ => return Err(Self::no_auth_prompt()),
            };
            if answers.len() != expected {
                return Err(ScError::new(
                    codes::INVALID_ARG,
                    "认证回答数量与提示问题数不一致",
                ));
            }
            let Some(pending) = prompts.current.take() else {
                return Err(Self::no_auth_prompt());
            };
            match pending.waiter {
                PromptWaiter::Auth(tx) => tx,
                PromptWaiter::HostKey(_) => return Err(Self::no_auth_prompt()),
            }
        };
        self.prompting.send_replace(false);
        let _ = waiter.send(answers);
        Ok(())
    }

    /// 关闭：先使请求与当前提示失效，再唤醒等待者/在途流；等待已进入的回调退出。
    pub(crate) fn close(&self) {
        let _callback = self
            .callbacks
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        self.callbacks_stopped.store(true, Ordering::SeqCst);
        let waiter = {
            let mut prompts = self
                .prompts
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            prompts.closed = true;
            self.closed.store(true, Ordering::SeqCst);
            prompts.current.take().map(|pending| pending.waiter)
        };
        self.prompting.send_replace(false);
        self.stopping.send_replace(true);
        self.cancel.cancel();
        drop(waiter);
    }

    pub(crate) async fn wait_released(&self, timeout: Duration) -> bool {
        let deadline = Instant::now() + timeout;
        loop {
            if self.tracker.is_empty() {
                return true;
            }
            if Instant::now() >= deadline {
                return false;
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    }
}

struct WorkerDone {
    inner: Arc<TestFlight>,
}

impl Drop for WorkerDone {
    fn drop(&mut self) {
        self.inner.worker_done.store(true, Ordering::SeqCst);
    }
}

async fn run_test(inner: Arc<TestFlight>, cfg: SessionConfig) {
    let _done = WorkerDone {
        inner: Arc::clone(&inner),
    };
    // 停止早于装配开始：不拨号、不触发任何测试结果。
    if inner.is_stopped() {
        return;
    }
    let Some(ssh_cfg) = cfg.ssh.as_ref() else {
        return;
    };
    let cancel = inner.cancel.clone();
    let flight = Flight::Test(Arc::clone(&inner));
    let outcome = connect_authenticated(&cfg, ssh_cfg, &flight, &cancel).await;
    match outcome {
        Ok(handle) => {
            if inner.is_stopped() {
                drop(handle);
                let _ = inner.wait_released(Duration::from_secs(1)).await;
                return;
            }
            let elapsed_ms = inner
                .started
                .elapsed()
                .as_millis()
                .min(u128::from(u64::MAX)) as u64;
            // 目标身份认证通过后立即发起有时限的主动断开，超时后仍取消流。
            let _ = tokio::time::timeout(
                Duration::from_secs(1),
                handle.disconnect(russh::Disconnect::ByApplication, "", "en"),
            )
            .await;
            drop(handle);
            let mut payload = Map::new();
            payload.insert("ok".into(), json!(true));
            payload.insert("elapsed_ms".into(), json!(elapsed_ms));
            let target = NodeInfo::target(ssh_cfg.host.clone(), ssh_cfg.port.unwrap_or(22));
            target.write_payload(&mut payload, Stage::Auth);
            let _ = inner.emit_final(payload);
            if !inner.wait_released(Duration::from_secs(1)).await {
                // 清理超时不把已通过的认证改报失败，只强制释放底层流。
                inner.cancel.cancel();
                let _ = inner.wait_released(Duration::from_secs(1)).await;
            }
        }
        Err(failure) => {
            cancel.cancel();
            inner.clear_prompt_after_failure();
            if failure.stopped || inner.is_stopped() {
                let _ = inner.wait_released(Duration::from_secs(1)).await;
                return;
            }
            let mut payload = Map::new();
            payload.insert("ok".into(), json!(false));
            payload.insert("diagnostic".into(), failure.diagnostic.to_json());
            failure.diagnostic.write_flat_payload(&mut payload);
            let _ = inner.emit_final(payload);
            let _ = inner.wait_released(Duration::from_secs(1)).await;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use std::path::PathBuf;
    use std::sync::atomic::AtomicUsize;
    use crate::session::Session;
    use tokio::sync::mpsc::UnboundedReceiver;

    // 仓库专用合成 Ed25519 测试密钥（与 ssh.rs / tunnel.rs 一致），不含真实凭据。
    const TEST_KEY: &str = "-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtzc2gtZW\nQyNTUxOQAAACAaa6OP4UTLxDuh3wO+roQU2fkqADgYF7isaKs/u5fdoAAAAJAHAVD+BwFQ\n/gAAAAtzc2gtZWQyNTUxOQAAACAaa6OP4UTLxDuh3wO+roQU2fkqADgYF7isaKs/u5fdoA\nAAAECqMbEvX2M26CUN+7i1gso0hlLWtsFpmjCISuIeGm7vjBpro4/hRMvEO6HfA76uhBTZ\n+SoAOBgXuKxoqz+7l92gAAAAC3NxdWFsbC10ZXN0AQI=\n-----END OPENSSH PRIVATE KEY-----";

    static TEMP_SEQ: AtomicUsize = AtomicUsize::new(0);

    struct TempFile(PathBuf);

    impl TempFile {
        fn new(tag: &str) -> Self {
            let path = std::env::temp_dir().join(format!(
                "squall-ssh-test-{tag}-{}-{}",
                std::process::id(),
                TEMP_SEQ.fetch_add(1, Ordering::SeqCst)
            ));
            let _ = std::fs::remove_file(&path);
            Self(path)
        }

        fn path(&self) -> &PathBuf {
            &self.0
        }
    }

    impl Drop for TempFile {
        fn drop(&mut self) {
            let _ = std::fs::remove_file(&self.0);
        }
    }

    fn test_key() -> russh::keys::PrivateKey {
        russh::keys::PrivateKey::from_openssh(TEST_KEY).unwrap()
    }

    fn known_hosts_for(ports: &[u16]) -> TempFile {
        let file = TempFile::new("known-hosts");
        let openssh = test_key().public_key().to_openssh().unwrap();
        let mut parts = openssh.split_whitespace();
        let (algo, blob) = (parts.next().unwrap_or(""), parts.next().unwrap_or(""));
        let mut content = String::new();
        for port in ports {
            content.push_str(&format!("127.0.0.1:{port} {algo} {blob}\n"));
        }
        std::fs::write(file.path(), content).unwrap();
        file
    }

    fn test_cfg(
        port: u16,
        auth: Value,
        known: &TempFile,
        timeout_ms: u64,
        hops: Vec<Value>,
    ) -> String {
        json!({
            "kind": "ssh",
            "cols": 80,
            "rows": 24,
            "ssh_ready_timeout": timeout_ms,
            "ssh": {
                "host": "127.0.0.1",
                "port": port,
                "username": "test",
                "auth": auth,
                "hops": hops,
                "known_hosts_path": known.path().to_string_lossy(),
            }
        })
        .to_string()
    }

    fn start_collected(
        request_id: &str,
        cfg: &str,
    ) -> (Arc<SshTest>, UnboundedReceiver<Value>, Arc<AtomicUsize>) {
        let (tx, rx) = tokio::sync::mpsc::unbounded_channel();
        let calls = Arc::new(AtomicUsize::new(0));
        let calls_cb = Arc::clone(&calls);
        let request = SshTest::start(request_id.to_string(), cfg, move |event| {
            calls_cb.fetch_add(1, Ordering::SeqCst);
            let _ = tx.send(event);
        })
        .unwrap();
        (request, rx, calls)
    }

    fn new_flight(id: &str) -> (Arc<TestFlight>, UnboundedReceiver<Value>) {
        let (tx, rx) = tokio::sync::mpsc::unbounded_channel();
        let inner = Arc::new(TestFlight::new(
            id.to_string(),
            Box::new(move |event| {
                let _ = tx.send(event);
            }),
            Instant::now(),
        ));
        (inner, rx)
    }

    async fn wait_event(
        rx: &mut UnboundedReceiver<Value>,
        timeout: Duration,
        predicate: impl Fn(&Value) -> bool,
    ) -> Value {
        let deadline = tokio::time::Instant::now() + timeout;
        loop {
            let left = deadline.saturating_duration_since(tokio::time::Instant::now());
            let event = tokio::time::timeout(left, rx.recv())
                .await
                .expect("等待测试事件超时")
                .expect("测试事件通道已关闭");
            if predicate(&event) {
                return event;
            }
        }
    }

    async fn wait_result(
        rx: &mut UnboundedReceiver<Value>,
        timeout: Duration,
    ) -> (Vec<Value>, Value) {
        let deadline = tokio::time::Instant::now() + timeout;
        let mut seen = Vec::new();
        loop {
            let left = deadline.saturating_duration_since(tokio::time::Instant::now());
            let event = tokio::time::timeout(left, rx.recv())
                .await
                .expect("等待测试结果超时")
                .expect("测试事件通道已关闭");
            if event["type"] == "ssh_test_result" {
                return (seen, event);
            }
            seen.push(event);
        }
    }

    async fn wait_worker_done(inner: &TestFlight, timeout: Duration) {
        let deadline = Instant::now() + timeout;
        while !inner.worker_done.load(Ordering::SeqCst) {
            assert!(Instant::now() < deadline, "后台任务应在限时内退出");
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    }

    /// 原始 TCP 服务：交换 SSH 版本后停滞在握手阶段；返回（端口、已接受、观察到断开）。
    async fn start_stall_server() -> (u16, oneshot::Receiver<()>, oneshot::Receiver<()>) {
        let listener = tokio::net::TcpListener::bind(("127.0.0.1", 0))
            .await
            .unwrap();
        let port = listener.local_addr().unwrap().port();
        let (accepted_tx, accepted_rx) = oneshot::channel();
        let (eof_tx, eof_rx) = oneshot::channel();
        runtime().spawn(async move {
            let Ok((mut stream, _)) = listener.accept().await else {
                return;
            };
            let _ = accepted_tx.send(());
            use tokio::io::AsyncReadExt;
            use tokio::io::AsyncWriteExt;
            let mut buf = [0u8; 4096];
            let mut sent_version = false;
            loop {
                match tokio::time::timeout(Duration::from_secs(3), stream.read(&mut buf)).await {
                    Ok(Ok(0)) | Ok(Err(_)) | Err(_) => {
                        let _ = eof_tx.send(());
                        break;
                    }
                    Ok(Ok(n)) => {
                        if !sent_version && buf[..n].windows(4).any(|w| w == b"SSH-") {
                            sent_version = true;
                            let _ = stream.write_all(b"SSH-2.0-SquallTest\r\n").await;
                        }
                    }
                }
            }
        });
        (port, accepted_rx, eof_rx)
    }

    #[tokio::test]
    async fn 测试握手停滞主动停止后回调静默并释放资源() {
        let (port, accepted_rx, eof_rx) = start_stall_server().await;
        let known = TempFile::new("kh-unused");
        let cfg = test_cfg(
            port,
            json!({ "Password": { "password": "pw" } }),
            &known,
            5000,
            vec![],
        );
        let (request, mut rx, calls) = start_collected("req-stop", &cfg);
        accepted_rx.await.unwrap();
        wait_event(&mut rx, Duration::from_secs(2), |event| {
            event["type"] == "ssh_test_progress" && event["payload"]["stage"] == "handshake"
        })
        .await;
        request.close();
        request.close();
        tokio::time::timeout(Duration::from_secs(1), eof_rx)
            .await
            .expect("服务端应观察到断开")
            .unwrap();
        let inner = &request.inner;
        assert!(
            inner.wait_released(Duration::from_secs(1)).await,
            "各段流与处理器应回到基线"
        );
        wait_worker_done(inner, Duration::from_secs(1)).await;
        let snapshot = calls.load(Ordering::SeqCst);
        while let Ok(event) = rx.try_recv() {
            assert_ne!(event["type"], "ssh_test_result", "主动停止不产生结果");
        }
        tokio::time::sleep(Duration::from_millis(80)).await;
        assert_eq!(calls.load(Ordering::SeqCst), snapshot, "关闭返回后不得再回调");
    }

    #[tokio::test]
    async fn 测试握手停滞超时上报3002并回收资源() {
        let (port, _accepted_rx, eof_rx) = start_stall_server().await;
        let known = TempFile::new("kh-unused");
        let cfg = test_cfg(
            port,
            json!({ "Password": { "password": "pw" } }),
            &known,
            150,
            vec![],
        );
        let (request, mut rx, _calls) = start_collected("req-timeout", &cfg);
        let (events, result) = wait_result(&mut rx, Duration::from_secs(2)).await;
        assert_eq!(result["ver"], 5);
        let payload = &result["payload"];
        assert_eq!(payload["ok"], false);
        assert_eq!(payload["request_id"], "req-timeout");
        let diagnostic = &payload["diagnostic"];
        assert_eq!(diagnostic["code"], 3002);
        assert_eq!(diagnostic["kind"], "timeout");
        assert_eq!(diagnostic["stage"], "handshake");
        assert_eq!(diagnostic["role"], "target");
        assert_eq!(diagnostic["host"], "127.0.0.1");
        assert_eq!(diagnostic["port"], port);
        assert_eq!(payload["stage"], "handshake");
        assert_eq!(payload["role"], "target");
        assert!(events.iter().any(|event| event["type"] == "ssh_test_progress"));
        tokio::time::timeout(Duration::from_secs(1), eof_rx)
            .await
            .expect("超时后应释放底层连接")
            .unwrap();
        let inner = &request.inner;
        assert!(inner.wait_released(Duration::from_secs(1)).await);
        wait_worker_done(inner, Duration::from_secs(1)).await;
        let mut result_count = 1;
        tokio::time::sleep(Duration::from_millis(80)).await;
        while let Ok(event) = rx.try_recv() {
            if event["type"] == "ssh_test_result" {
                result_count += 1;
            }
        }
        assert_eq!(result_count, 1, "自然失败只允许一个结果");
        request.close();
    }

    #[tokio::test]
    async fn 测试关闭等待在途回调且返回后静默() {
        let (port, accepted_rx, _eof_rx) = start_stall_server().await;
        let known = TempFile::new("kh-barrier");
        let cfg = test_cfg(
            port,
            json!({ "Password": { "password": "pw" } }),
            &known,
            5000,
            vec![],
        );
        let (entered_tx, entered_rx) = std::sync::mpsc::channel();
        let (release_tx, release_rx) = std::sync::mpsc::channel();
        let release_rx = std::sync::Mutex::new(release_rx);
        let entered_tx = std::sync::Mutex::new(entered_tx);
        let first = Arc::new(AtomicBool::new(true));
        let calls = Arc::new(AtomicUsize::new(0));
        let calls_cb = Arc::clone(&calls);
        let request = SshTest::start("req-barrier".into(), &cfg, move |_event: Value| {
            calls_cb.fetch_add(1, Ordering::SeqCst);
            if first.swap(false, Ordering::SeqCst) {
                let _ = entered_tx.lock().unwrap().send(());
                let _ = release_rx
                    .lock()
                    .unwrap()
                    .recv_timeout(Duration::from_secs(3));
            }
        })
        .unwrap();
        entered_rx
            .recv_timeout(Duration::from_secs(2))
            .expect("应进入首个回调");
        let closer_request = Arc::clone(&request);
        let (done_tx, done_rx) = std::sync::mpsc::channel();
        let closer = std::thread::spawn(move || {
            closer_request.close();
            let _ = done_tx.send(());
        });
        assert!(
            done_rx.recv_timeout(Duration::from_millis(50)).is_err(),
            "close 应等待已进入的回调退出"
        );
        release_tx.send(()).unwrap();
        done_rx
            .recv_timeout(Duration::from_secs(2))
            .expect("回调释放后 close 应返回");
        closer.join().unwrap();
        let inner = &request.inner;
        assert!(inner.wait_released(Duration::from_secs(1)).await);
        let snapshot = calls.load(Ordering::SeqCst);
        tokio::time::sleep(Duration::from_millis(100)).await;
        assert_eq!(calls.load(Ordering::SeqCst), snapshot, "close 返回后不得再调用回调");
        drop(accepted_rx);
    }

    #[tokio::test]
    async fn 测试主机指纹提示原子匹配且旧答重复无效() {
        let (inner, mut rx) = new_flight("req-prompt");
        let node = NodeInfo::hop(2, "127.0.0.1", 2222);
        let ask_inner = Arc::clone(&inner);
        let ask = runtime().spawn(async move {
            ask_inner
                .ask_host_key(&node, "unknown", "ssh-ed25519", "SHA256:test")
                .await
        });
        let event = wait_event(&mut rx, Duration::from_secs(1), |event| {
            event["type"] == "host_key_prompt"
        })
        .await;
        let prompt_id = event["payload"]["prompt_id"].as_u64().unwrap();
        assert_eq!(event["ver"], 5);
        assert_eq!(event["payload"]["request_id"], "req-prompt");
        assert_eq!(event["payload"]["role"], "hop");
        assert_eq!(event["payload"]["hop_index"], 2);
        assert_eq!(event["payload"]["stage"], "host_key");
        assert_eq!(event["payload"]["host"], "127.0.0.1");
        assert_eq!(event["payload"]["port"], 2222);
        assert_eq!(
            inner.answer(prompt_id, vec![]).unwrap_err().code,
            codes::ANSWER_WITHOUT_PROMPT,
            "类型不符不消费主机提示"
        );
        assert_eq!(
            inner
                .confirm_host_key(prompt_id + 1, true)
                .unwrap_err()
                .code,
            codes::ANSWER_WITHOUT_PROMPT
        );
        assert_eq!(inner.confirm_host_key(prompt_id, true).unwrap(), ());
        assert_eq!(
            inner
                .confirm_host_key(prompt_id, true)
                .unwrap_err()
                .code,
            codes::ANSWER_WITHOUT_PROMPT,
            "重复提交无效"
        );
        assert_eq!(ask.await.unwrap(), HostKeyAnswer::Accept);
        inner.close();
    }

    #[tokio::test]
    async fn 测试交互提示零问题空答有效且多轮旧答无效() {
        let (inner, mut rx) = new_flight("req-auth");
        let node = NodeInfo::target("127.0.0.1", 22);
        let node1 = node.clone();
        let round1 = Arc::clone(&inner);
        let ask1 = runtime().spawn(async move {
            round1
                .ask_auth_prompt(&node1, "test", "code", json!([]), true)
                .await
        });
        let event1 = wait_event(&mut rx, Duration::from_secs(1), |event| {
            event["type"] == "auth_prompt"
        })
        .await;
        let prompt1 = event1["payload"]["prompt_id"].as_u64().unwrap();
        assert_eq!(prompt1, 1);
        assert_eq!(event1["payload"]["request_id"], "req-auth");
        assert_eq!(event1["payload"]["stage"], "auth");
        assert_eq!(event1["payload"]["role"], "target");
        assert_eq!(event1["payload"]["prefill_password"], true);
        assert_eq!(
            inner.answer(prompt1, vec!["x".into()]).unwrap_err().code,
            codes::INVALID_ARG,
            "零问题时空回答外的数量不匹配"
        );
        assert_eq!(inner.answer(prompt1, vec![]).unwrap(), ());
        assert_eq!(ask1.await.unwrap().unwrap(), Vec::<String>::new());

        let node2 = node.clone();
        let round2 = Arc::clone(&inner);
        let prompts = json!([
            { "prompt": "A", "echo": false },
            { "prompt": "B", "echo": true }
        ]);
        let ask2 = runtime().spawn(async move {
            round2
                .ask_auth_prompt(&node2, "test", "2fa", prompts, false)
                .await
        });
        let event2 = wait_event(&mut rx, Duration::from_secs(1), |event| {
            event["type"] == "auth_prompt"
        })
        .await;
        let prompt2 = event2["payload"]["prompt_id"].as_u64().unwrap();
        assert_eq!(prompt2, 2);
        assert_eq!(
            inner
                .answer(prompt1, vec!["old".into(), "old".into()])
                .unwrap_err()
                .code,
            codes::ANSWER_WITHOUT_PROMPT,
            "上一轮回答不得影响当前提示"
        );
        assert_eq!(
            inner.confirm_host_key(prompt2, true).unwrap_err().code,
            codes::ANSWER_WITHOUT_PROMPT
        );
        assert_eq!(
            inner.answer(prompt2, vec!["one".into()]).unwrap_err().code,
            codes::INVALID_ARG,
            "数量错误不消费当前提示"
        );
        assert_eq!(
            inner
                .answer(prompt2, vec!["a".into(), "b".into()])
                .unwrap(),
            ()
        );
        assert_eq!(
            inner
                .answer(prompt2, vec!["a".into(), "b".into()])
                .unwrap_err()
                .code,
            codes::ANSWER_WITHOUT_PROMPT,
            "重复提交无效"
        );
        assert_eq!(
            ask2.await.unwrap().unwrap(),
            vec!["a".to_string(), "b".to_string()]
        );

        let node3 = node.clone();
        let round3 = Arc::clone(&inner);
        let ask3 = runtime().spawn(async move {
            round3
                .ask_auth_prompt(
                    &node3,
                    "test",
                    "stop",
                    json!([{ "prompt": "C", "echo": false }]),
                    false,
                )
                .await
        });
        let event3 = wait_event(&mut rx, Duration::from_secs(1), |event| {
            event["type"] == "auth_prompt"
        })
        .await;
        let prompt3 = event3["payload"]["prompt_id"].as_u64().unwrap();
        assert_eq!(prompt3, 3);
        inner.close();
        assert_eq!(ask3.await.unwrap().unwrap_err(), AuthPromptError::Stopped);
        assert_eq!(
            inner
                .answer(prompt3, vec!["c".into()])
                .unwrap_err()
                .code,
            codes::ANSWER_WITHOUT_PROMPT
        );
        inner.close();
    }

    #[tokio::test]
    async fn 测试正式建连失败事件带第五版诊断与一致错误码() {
        let listener = tokio::net::TcpListener::bind(("127.0.0.1", 0))
            .await
            .unwrap();
        let port = listener.local_addr().unwrap().port();
        drop(listener);
        let known = TempFile::new("kh-formal");
        let cfg_json = json!({
            "kind": "ssh",
            "ssh_ready_timeout": 5000,
            "ssh": {
                "host": "127.0.0.1",
                "port": port,
                "username": "u",
                "auth": { "Password": { "password": "x" } },
                "known_hosts_path": known.path().to_string_lossy(),
            }
        });
        let cfg: SessionConfig = serde_json::from_value(cfg_json).unwrap();
        let session = Session::new_ssh(&cfg, cfg.ssh.clone().unwrap());
        let deadline = Instant::now() + Duration::from_secs(6);
        let mut closed = None;
        while Instant::now() < deadline {
            if let Some(value) = session.test_pending_events().iter().find_map(|raw| {
                let value: Value = serde_json::from_str(raw).ok()?;
                (value["type"] == "session_closed").then_some(value)
            }) {
                closed = Some(value);
                break;
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        let closed = closed.expect("应收到 session_closed");
        assert_eq!(closed["ver"], 5);
        assert_eq!(closed["payload"]["reason"], "error");
        assert_eq!(closed["payload"]["code"], 3001);
        assert_eq!(closed["payload"]["message"], "目标主机拒绝连接", "网络错误不回传原始错误文本");
        let diagnostic = &closed["payload"]["diagnostic"];
        assert_eq!(diagnostic["code"], 3001);
        assert_eq!(diagnostic["kind"], "refused");
        assert_eq!(diagnostic["stage"], "connect");
        assert_eq!(diagnostic["role"], "target");
        assert_eq!(diagnostic["host"], "127.0.0.1");
        assert_eq!(diagnostic["port"], port);
        assert_eq!(diagnostic["code"], closed["payload"]["code"]);
        session.close();
    }

    #[derive(Clone)]
    struct ForwardingServer {
        auth_ok: Arc<AtomicUsize>,
    }

    impl russh::server::Server for ForwardingServer {
        type Handler = Self;

        fn new_client(&mut self, _: Option<std::net::SocketAddr>) -> Self {
            self.clone()
        }
    }

    impl russh::server::Handler for ForwardingServer {
        type Error = russh::Error;

        async fn auth_password(
            &mut self,
            user: &str,
            password: &str,
        ) -> Result<russh::server::Auth, Self::Error> {
            if user == "test" && password == "pw" {
                self.auth_ok.fetch_add(1, Ordering::SeqCst);
                Ok(russh::server::Auth::Accept)
            } else {
                Ok(russh::server::Auth::reject())
            }
        }

        async fn channel_open_direct_tcpip(
            &mut self,
            channel: russh::Channel<russh::server::Msg>,
            host_to_connect: &str,
            port_to_connect: u32,
            _originator_address: &str,
            _originator_port: u32,
            reply: russh::server::ChannelOpenHandle,
            _session: &mut russh::server::Session,
        ) -> Result<(), Self::Error> {
            reply.accept().await;
            let host = host_to_connect.to_string();
            let port = port_to_connect as u16;
            runtime().spawn(async move {
                if let Ok(mut tcp) = tokio::net::TcpStream::connect((host.as_str(), port)).await {
                    let mut channel_stream = channel.into_stream();
                    let _ = tokio::io::copy_bidirectional(&mut channel_stream, &mut tcp).await;
                }
            });
            Ok(())
        }
    }

    async fn start_forwarding_server(hop2_port: u16) -> (u16, Arc<AtomicUsize>, tokio::task::JoinHandle<()>) {
        use russh::server::Server as _;
        let listener = tokio::net::TcpListener::bind(("127.0.0.1", 0))
            .await
            .unwrap();
        let port = listener.local_addr().unwrap().port();
        let auth_ok = Arc::new(AtomicUsize::new(0));
        let server_cfg = Arc::new(russh::server::Config {
            keys: vec![test_key()],
            auth_rejection_time: Duration::ZERO,
            auth_rejection_time_initial: Some(Duration::ZERO),
            ..Default::default()
        });
        let mut server = ForwardingServer {
            auth_ok: Arc::clone(&auth_ok),
        };
        let _ = hop2_port;
        let task = runtime().spawn(async move {
            let _ = server.run_on_socket(server_cfg, &listener).await;
        });
        (port, auth_ok, task)
    }

    #[tokio::test]
    async fn 测试首跳已认证时中间跳板停滞停止后释放全部连接() {
        let (hop2_port, hop2_accepted, hop2_eof) = start_stall_server().await;
        let (hop1_port, hop1_auth_ok, hop1_task) = start_forwarding_server(hop2_port).await;
        let known = known_hosts_for(&[hop1_port]);
        let hops = vec![
            json!({
                "host": "127.0.0.1",
                "port": hop1_port,
                "username": "test",
                "auth": { "Password": { "password": "pw" } }
            }),
            json!({
                "host": "127.0.0.1",
                "port": hop2_port,
                "username": "test",
                "auth": { "Password": { "password": "x" } }
            }),
        ];
        let cfg = test_cfg(
            1,
            json!({ "Password": { "password": "x" } }),
            &known,
            5000,
            hops,
        );
        let (request, mut rx, calls) = start_collected("req-hops-stop", &cfg);
        hop2_accepted.await.unwrap();
        let event = wait_event(&mut rx, Duration::from_secs(2), |event| {
            event["type"] == "ssh_test_progress"
                && event["payload"]["stage"] == "handshake"
                && event["payload"]["role"] == "hop"
                && event["payload"]["hop_index"] == 2
        })
        .await;
        assert_eq!(event["payload"]["host"], "127.0.0.1");
        assert_eq!(event["payload"]["port"], hop2_port);
        assert_eq!(hop1_auth_ok.load(Ordering::SeqCst), 1);
        request.close();
        tokio::time::timeout(Duration::from_secs(1), hop2_eof)
            .await
            .expect("中间跳板应观察到断开")
            .unwrap();
        let inner = &request.inner;
        assert!(
            inner.wait_released(Duration::from_secs(1)).await,
            "首跳与中间流/处理器应全部释放"
        );
        wait_worker_done(inner, Duration::from_secs(1)).await;
        let snapshot = calls.load(Ordering::SeqCst);
        while let Ok(event) = rx.try_recv() {
            assert_ne!(event["type"], "ssh_test_result", "主动停止不产生结果");
        }
        tokio::time::sleep(Duration::from_millis(80)).await;
        assert_eq!(calls.load(Ordering::SeqCst), snapshot, "关闭返回后不得再回调");
        hop1_task.abort();
    }

    #[cfg(unix)]
    static AGENT_ENV_LOCK: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

    #[cfg(unix)]
    struct AgentEnvGuard;

    #[cfg(unix)]
    impl AgentEnvGuard {
        fn set_path(path: &std::path::Path) -> Self {
            *crate::ssh::TEST_AGENT_PATH.lock().unwrap() = Some(path.to_owned());
            Self
        }
    }

    #[cfg(unix)]
    impl Drop for AgentEnvGuard {
        fn drop(&mut self) {
            *crate::ssh::TEST_AGENT_PATH.lock().unwrap() = None;
        }
    }

    #[cfg(unix)]
    #[derive(Clone)]
    enum FakeAgentMode {
        Malformed,
        Empty,
        Idle,
        Identities(Arc<Vec<FakeIdentity>>),
    }

    #[cfg(unix)]
    #[derive(Clone)]
    struct FakeIdentity {
        public: russh::keys::PublicKey,
        private: Option<russh::keys::PrivateKey>,
        allow_sign: bool,
    }

    #[cfg(unix)]
    impl FakeIdentity {
        fn from_private(private: &russh::keys::PrivateKey, allow_sign: bool) -> Self {
            Self {
                public: private.public_key().clone(),
                private: Some(private.clone()),
                allow_sign,
            }
        }

        fn public_only(public: russh::keys::PublicKey) -> Self {
            Self {
                public,
                private: None,
                allow_sign: false,
            }
        }
    }

    #[cfg(unix)]
    struct FakeAgentServer {
        path: PathBuf,
        task: tokio::task::JoinHandle<()>,
    }

    #[cfg(unix)]
    impl Drop for FakeAgentServer {
        fn drop(&mut self) {
            self.task.abort();
            let _ = std::fs::remove_file(&self.path);
        }
    }

    #[cfg(unix)]
    fn put_ssh_string(out: &mut Vec<u8>, data: &[u8]) {
        out.extend_from_slice(&(data.len() as u32).to_be_bytes());
        out.extend_from_slice(data);
    }

    #[cfg(unix)]
    fn take_ssh_string(reader: &mut &[u8]) -> Vec<u8> {
        if reader.len() < 4 {
            *reader = &[];
            return Vec::new();
        }
        let len = u32::from_be_bytes([reader[0], reader[1], reader[2], reader[3]]) as usize;
        *reader = &reader[4..];
        if reader.len() < len {
            let data = reader.to_vec();
            *reader = &[];
            return data;
        }
        let data = reader[..len].to_vec();
        *reader = &reader[len..];
        data
    }

    #[cfg(unix)]
    async fn read_agent_frame(
        stream: &mut tokio::net::UnixStream,
    ) -> std::io::Result<Vec<u8>> {
        use tokio::io::AsyncReadExt;
        let mut len = [0u8; 4];
        stream.read_exact(&mut len).await?;
        let len = u32::from_be_bytes(len) as usize;
        if len > 1_000_000 {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "agent 帧过长",
            ));
        }
        let mut payload = vec![0u8; len];
        stream.read_exact(&mut payload).await?;
        Ok(payload)
    }

    #[cfg(unix)]
    async fn write_agent_frame(stream: &mut tokio::net::UnixStream, payload: &[u8]) {
        use tokio::io::AsyncWriteExt;
        let _ = stream
            .write_all(&(payload.len() as u32).to_be_bytes())
            .await;
        let _ = stream.write_all(payload).await;
        let _ = stream.flush().await;
    }

    #[cfg(unix)]
    async fn serve_fake_agent_connection(
        mut stream: tokio::net::UnixStream,
        mode: FakeAgentMode,
    ) {
        loop {
            let Ok(frame) = read_agent_frame(&mut stream).await else {
                break;
            };
            let Some(&kind) = frame.first() else {
                break;
            };
            match (kind, &mode) {
                (11, FakeAgentMode::Malformed) => {
                    write_agent_frame(&mut stream, &[12, 0, 0]).await;
                }
                (11, FakeAgentMode::Empty) => {
                    let mut out = vec![12u8];
                    out.extend_from_slice(&0u32.to_be_bytes());
                    write_agent_frame(&mut stream, &out).await;
                }
                (11, FakeAgentMode::Identities(identities)) => {
                    let mut out = vec![12u8];
                    out.extend_from_slice(&(identities.len() as u32).to_be_bytes());
                    for identity in identities.iter() {
                        let blob = identity.public.to_bytes().unwrap();
                        put_ssh_string(&mut out, &blob);
                        put_ssh_string(&mut out, b"test");
                    }
                    write_agent_frame(&mut stream, &out).await;
                }
                (13, FakeAgentMode::Identities(identities)) => {
                    let mut reader = &frame[1..];
                    let key_blob = take_ssh_string(&mut reader);
                    let data = take_ssh_string(&mut reader);
                    let identity = identities
                        .iter()
                        .find(|identity| identity.public.to_bytes().is_ok_and(|blob| blob == key_blob));
                    let response = match identity {
                        Some(identity) if identity.allow_sign => {
                            if let Some(private) = &identity.private {
                                use russh::keys::signature::Signer as _;
                                match private.try_sign(&data) {
                                    Ok(signature) => {
                                        let mut inner = Vec::new();
                                        put_ssh_string(
                                            &mut inner,
                                            signature.algorithm().as_str().as_bytes(),
                                        );
                                        put_ssh_string(&mut inner, signature.as_bytes());
                                        let mut out = vec![14u8];
                                        put_ssh_string(&mut out, &inner);
                                        Some(out)
                                    }
                                    Err(_) => None,
                                }
                            } else {
                                None
                            }
                        }
                        _ => None,
                    };
                    match response {
                        Some(out) => write_agent_frame(&mut stream, &out).await,
                        None => write_agent_frame(&mut stream, &[5]).await,
                    }
                }
                _ => write_agent_frame(&mut stream, &[5]).await,
            }
        }
    }

    #[cfg(unix)]
    fn start_fake_agent(mode: FakeAgentMode) -> FakeAgentServer {
        let path = std::env::temp_dir().join(format!(
            "a{}-{:x}",
            std::process::id(),
            TEMP_SEQ.fetch_add(1, Ordering::SeqCst)
        ));
        let _ = std::fs::remove_file(&path);
        let listener = tokio::net::UnixListener::bind(&path).unwrap();
        let task = runtime().spawn(async move {
            loop {
                let Ok((mut stream, _)) = listener.accept().await else {
                    break;
                };
                let mode = mode.clone();
                runtime().spawn(async move {
                    match mode {
                        FakeAgentMode::Idle => {
                            use tokio::io::AsyncReadExt;
                            let mut buf = [0u8; 4096];
                            loop {
                                match stream.read(&mut buf).await {
                                    Ok(0) | Err(_) => break,
                                    Ok(_) => {}
                                }
                            }
                        }
                        other => serve_fake_agent_connection(stream, other).await,
                    }
                });
            }
        });
        FakeAgentServer { path, task }
    }

    #[cfg(unix)]
    #[derive(Clone)]
    struct AuthTestServer {
        accept_blob: Option<Vec<u8>>,
        attempts: Arc<AtomicUsize>,
    }

    #[cfg(unix)]
    impl russh::server::Server for AuthTestServer {
        type Handler = Self;

        fn new_client(&mut self, _: Option<std::net::SocketAddr>) -> Self {
            self.clone()
        }
    }

    #[cfg(unix)]
    impl russh::server::Handler for AuthTestServer {
        type Error = russh::Error;

        async fn auth_publickey(
            &mut self,
            _user: &str,
            key: russh::server::VerifiedPublicKey<'_>,
        ) -> Result<russh::server::Auth, Self::Error> {
            self.attempts.fetch_add(1, Ordering::SeqCst);
            let blob = key.public_key.to_bytes().unwrap_or_default();
            if self.accept_blob.as_deref() == Some(blob.as_slice()) {
                Ok(russh::server::Auth::Accept)
            } else {
                Ok(russh::server::Auth::reject())
            }
        }
    }

    #[cfg(unix)]
    struct AuthServer {
        port: u16,
        attempts: Arc<AtomicUsize>,
        task: tokio::task::JoinHandle<()>,
    }

    #[cfg(unix)]
    impl Drop for AuthServer {
        fn drop(&mut self) {
            self.task.abort();
        }
    }

    #[cfg(unix)]
    async fn start_auth_server(accept_blob: Option<Vec<u8>>, restrict_preferred: bool) -> AuthServer {
        use russh::server::Server as _;
        let listener = tokio::net::TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let attempts = Arc::new(AtomicUsize::new(0));
        let mut config = russh::server::Config {
            keys: vec![test_key()],
            auth_rejection_time: Duration::ZERO,
            auth_rejection_time_initial: Some(Duration::ZERO),
            ..Default::default()
        };
        if restrict_preferred {
            config.preferred.key = std::borrow::Cow::Owned(vec![
                russh::keys::Algorithm::Ed25519,
                russh::keys::Algorithm::Rsa { hash: None },
            ]);
        }
        let mut server = AuthTestServer {
            accept_blob,
            attempts: Arc::clone(&attempts),
        };
        let task = runtime().spawn(async move {
            let _ = server.run_on_socket(Arc::new(config), &listener).await;
        });
        AuthServer {
            port,
            attempts,
            task,
        }
    }

    #[cfg(unix)]
    async fn run_agent_request(
        server_port: u16,
        timeout_ms: u64,
        request_id: &str,
    ) -> (Vec<Value>, Value, Arc<SshTest>, UnboundedReceiver<Value>) {
        let known = known_hosts_for(&[server_port]);
        let cfg = test_cfg(server_port, json!("Agent"), &known, timeout_ms, vec![]);
        let (request, mut rx, _calls) = start_collected(request_id, &cfg);
        let (events, result) = wait_result(&mut rx, Duration::from_secs(3)).await;
        (events, result, request, rx)
    }

    #[cfg(unix)]
    fn assert_agent_failure(
        result: &Value,
        request_id: &str,
        kind: &str,
        code: i32,
        agent_reason: Option<&str>,
    ) {
        assert_eq!(result["ver"], 5);
        let payload = &result["payload"];
        assert_eq!(payload["ok"], false);
        assert_eq!(payload["request_id"], request_id);
        let diagnostic = &payload["diagnostic"];
        assert_eq!(diagnostic["code"], code);
        assert_eq!(diagnostic["kind"], kind);
        assert_eq!(diagnostic["stage"], "auth");
        assert_eq!(diagnostic["role"], "target");
        assert_eq!(diagnostic["auth_method"], "agent");
        assert_eq!(payload["stage"], "auth");
        assert_eq!(payload["role"], "target");
        match agent_reason {
            Some(reason) => assert_eq!(diagnostic["agent_reason"], reason),
            None => assert!(diagnostic.get("agent_reason").is_none()),
        }
        assert_eq!(diagnostic["code"], result["payload"]["diagnostic"]["code"]);
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn 测试agent不可用枚举失败与无身份分类() {
        let _lock = AGENT_ENV_LOCK.lock().await;
        // 不可用时仅连接不存在的测试套接字。
        {
            let missing = TempFile::new("missing-agent");
            let _env = AgentEnvGuard::set_path(missing.path());
            let server = start_auth_server(None, false).await;
            let (_events, result, request, _rx) =
                run_agent_request(server.port, 500, "req-agent-missing").await;
            assert_agent_failure(
                &result,
                "req-agent-missing",
                "agent",
                3001,
                Some("unavailable"),
            );
            request.close();
        }
        // 枚举失败：身份应答帧畸形
        {
            let agent = start_fake_agent(FakeAgentMode::Malformed);
            let _env = AgentEnvGuard::set_path(&agent.path);
            let server = start_auth_server(None, false).await;
            let (_events, result, request, _rx) =
                run_agent_request(server.port, 500, "req-agent-enum").await;
            assert_agent_failure(
                &result,
                "req-agent-enum",
                "agent",
                3001,
                Some("enumeration"),
            );
            request.close();
        }
        // 无身份
        {
            let agent = start_fake_agent(FakeAgentMode::Empty);
            let _env = AgentEnvGuard::set_path(&agent.path);
            let server = start_auth_server(None, false).await;
            let (_events, result, request, _rx) =
                run_agent_request(server.port, 500, "req-agent-empty").await;
            assert_agent_failure(
                &result,
                "req-agent-empty",
                "agent",
                2001,
                Some("no_identity"),
            );
            assert_eq!(server.attempts.load(Ordering::SeqCst), 0);
            request.close();
        }
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn 测试agent签名失败明确拒绝与算法不兼容分类() {
        let _lock = AGENT_ENV_LOCK.lock().await;
        // 本地签名失败
        {
            let identity = FakeIdentity::from_private(&test_key(), false);
            let agent = start_fake_agent(FakeAgentMode::Identities(Arc::new(vec![identity])));
            let _env = AgentEnvGuard::set_path(&agent.path);
            let server = start_auth_server(None, false).await;
            let (_events, result, request, _rx) =
                run_agent_request(server.port, 500, "req-agent-sign").await;
            assert_agent_failure(
                &result,
                "req-agent-sign",
                "agent",
                2001,
                Some("sign_failed"),
            );
            request.close();
        }
        // 服务端明确拒绝
        {
            let identity = FakeIdentity::from_private(&test_key(), true);
            let agent = start_fake_agent(FakeAgentMode::Identities(Arc::new(vec![identity])));
            let _env = AgentEnvGuard::set_path(&agent.path);
            let server = start_auth_server(None, false).await;
            let (_events, result, request, _rx) =
                run_agent_request(server.port, 500, "req-agent-reject").await;
            assert_agent_failure(&result, "req-agent-reject", "auth_rejected", 2001, None);
            assert_eq!(server.attempts.load(Ordering::SeqCst), 1);
            request.close();
        }
        // RSA 算法不兼容：服务端只声明旧版 RSA，无 rsa-sha2
        {
            let rsa_public = russh::keys::PublicKey::from_openssh(
                include_str!("ssh_pem_samples/rsa_pub.txt").trim(),
            )
            .unwrap();
            let agent = start_fake_agent(FakeAgentMode::Identities(Arc::new(vec![
                FakeIdentity::public_only(rsa_public),
            ])));
            let _env = AgentEnvGuard::set_path(&agent.path);
            let server = start_auth_server(None, true).await;
            let (_events, result, request, _rx) =
                run_agent_request(server.port, 1500, "req-agent-rsa").await;
            assert_agent_failure(&result, "req-agent-rsa", "rsa_sha2", 2001, None);
            assert_eq!(server.attempts.load(Ordering::SeqCst), 0);
            request.close();
        }
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn 测试agent混合失败与首个身份失败后续成功() {
        let _lock = AGENT_ENV_LOCK.lock().await;
        let second_key =
            russh::keys::decode_secret_key(include_str!("ssh_pem_samples/ed25519_pkcs8.pem"), None)
                .unwrap();
        assert_ne!(
            second_key.public_key().to_bytes().unwrap(),
            test_key().public_key().to_bytes().unwrap()
        );
        // 混合失败：首个身份签名失败，第二个身份被服务端拒绝
        {
            let identities = Arc::new(vec![
                FakeIdentity::from_private(&test_key(), false),
                FakeIdentity::from_private(&second_key, true),
            ]);
            let agent = start_fake_agent(FakeAgentMode::Identities(identities));
            let _env = AgentEnvGuard::set_path(&agent.path);
            let server = start_auth_server(None, false).await;
            let (_events, result, request, _rx) =
                run_agent_request(server.port, 500, "req-agent-mixed").await;
            assert_agent_failure(&result, "req-agent-mixed", "auth_failed", 2001, None);
            request.close();
        }
        // 首个身份失败后第二个身份成功：只发成功结果
        {
            let identities = Arc::new(vec![
                FakeIdentity::from_private(&test_key(), false),
                FakeIdentity::from_private(&second_key, true),
            ]);
            let agent = start_fake_agent(FakeAgentMode::Identities(identities));
            let _env = AgentEnvGuard::set_path(&agent.path);
            let accept_blob = second_key.public_key().to_bytes().unwrap();
            let server = start_auth_server(Some(accept_blob), false).await;
            let (_events, result, request, mut rx) =
                run_agent_request(server.port, 500, "req-agent-continue").await;
            assert_eq!(result["ver"], 5);
            let payload = &result["payload"];
            assert_eq!(payload["ok"], true);
            assert_eq!(payload["request_id"], "req-agent-continue");
            assert!(payload["elapsed_ms"].as_u64().is_some());
            assert!(payload.get("diagnostic").is_none());
            assert_eq!(server.attempts.load(Ordering::SeqCst), 1);
            tokio::time::sleep(Duration::from_millis(80)).await;
            while let Ok(event) = rx.try_recv() {
                assert_ne!(event["type"], "ssh_test_result", "只允许一个结果");
            }
            request.close();
        }
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn 测试agent超时与正式连接同一分类() {
        let _lock = AGENT_ENV_LOCK.lock().await;
        // 测试请求：Agent 不响应请求身份，按网络预算返回 3002
        {
            let agent = start_fake_agent(FakeAgentMode::Idle);
            let _env = AgentEnvGuard::set_path(&agent.path);
            let server = start_auth_server(None, false).await;
            let (_events, result, request, _rx) =
                run_agent_request(server.port, 150, "req-agent-timeout").await;
            assert_agent_failure(&result, "req-agent-timeout", "timeout", 3002, None);
            assert!(request.inner.wait_released(Duration::from_secs(1)).await);
            wait_worker_done(&request.inner, Duration::from_secs(1)).await;
            request.close();
        }
        // 正式连接：同一无身份错误分类且事件携带 v5 诊断
        {
            let agent = start_fake_agent(FakeAgentMode::Empty);
            let _env = AgentEnvGuard::set_path(&agent.path);
            let server = start_auth_server(None, false).await;
            let known = known_hosts_for(&[server.port]);
            let cfg_json = json!({
                "kind": "ssh",
                "ssh_ready_timeout": 500,
                "ssh": {
                    "host": "127.0.0.1",
                    "port": server.port,
                    "username": "test",
                    "auth": "Agent",
                    "known_hosts_path": known.path().to_string_lossy(),
                }
            });
            let cfg: SessionConfig = serde_json::from_value(cfg_json).unwrap();
            let session = Session::new_ssh(&cfg, cfg.ssh.clone().unwrap());
            let deadline = Instant::now() + Duration::from_secs(2);
            let mut closed = None;
            while Instant::now() < deadline {
                if let Some(value) = session.test_pending_events().iter().find_map(|raw| {
                    let value: Value = serde_json::from_str(raw).ok()?;
                    (value["type"] == "session_closed").then_some(value)
                }) {
                    closed = Some(value);
                    break;
                }
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
            let closed = closed.expect("正式连接应关闭一次");
            assert_eq!(closed["ver"], 5);
            assert_eq!(closed["payload"]["reason"], "error");
            assert_eq!(closed["payload"]["code"], 2001);
            assert!(
                closed["payload"]["message"].as_str().is_some_and(|message| message.starts_with("ssh-agent 无可用身份")),
                "认证错误保留核心固定文案"
            );
            let diagnostic = &closed["payload"]["diagnostic"];
            assert_eq!(diagnostic["code"], 2001);
            assert_eq!(diagnostic["kind"], "agent");
            assert_eq!(diagnostic["agent_reason"], "no_identity");
            assert_eq!(diagnostic["stage"], "auth");
            assert_eq!(diagnostic["role"], "target");
            assert_eq!(diagnostic["auth_method"], "agent");
            assert_eq!(server.attempts.load(Ordering::SeqCst), 0);
            session.close();
        }
    }
}
