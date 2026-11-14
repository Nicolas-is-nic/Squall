//! 终端遥测采样（设计方案 agent_docs/2026-11-09-Squall遥测侧栏设计方案.md M-T2）
//!
//! - 独立 SSH exec 通道周期采样 /proc（每轮开 channel 用完即关；不进 PTY，不污染用户终端）
//! - 事件 `telemetry_sample` 经既有 on_event_json 总线投递（Swift 侧专用订阅槽消费，见契约 3/D4）
//! - 失败分类：unsupported（一次即停）/ timeout（连续 5 轮熔断）/ closed（尽力而为，
//!   真实断开路径受 is_closed 抑制不保证送达，UI 以 session_closed 链路为准）
//! - spawn 任务无法用 FFI 层 panic_guard 覆盖：外层守护任务 await 内层句柄，
//!   panic（JoinError::is_panic）时发 err:"panic" 后退出（设计文档 §6.1，零新依赖实现）

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use serde_json::json;

use crate::error::{codes, ScError};
use crate::session::Session;

/// 采样命令：一次 exec 同时取 CPU 计数与内存水位（对齐参考实现的数据源）
pub(crate) const SAMPLE_CMD: &str = "cat /proc/stat /proc/meminfo";
/// 连续失败熔断阈值
const MAX_FAIL_STREAK: u32 = 5;
/// 磁盘采样命令：POSIX 口径（不依赖 GNU 的 -T；不用 `||` 兜底——GNU df 在个别挂载点
/// stat 失败时仍会输出完整表却返回非零，兜底命令会把第二张表混进同一份 stdout）
pub(crate) const DISK_CMD: &str = "df -Pk";
/// 磁盘采样间隔（秒）：水位变化慢，独立低频，不给远端添额外负担
const DISK_INTERVAL_SECS: u64 = 60;
/// 磁盘链路独立熔断阈值（不连坐 CPU/内存）
const DISK_MAX_FAIL_STREAK: u32 = 3;
/// 单轮最多上报的挂载点
const DISK_MAX_ENTRIES: usize = 8;

/// exec 结果（stdout + exit code）
pub(crate) type ExecOutput = (String, i32);
/// boxed future（dyn 兼容；russh 异步执行用）
pub(crate) type ExecFuture = std::pin::Pin<Box<dyn std::future::Future<Output = Result<ExecOutput, TransportFailure>> + Send>>;

/// 传输抽象：采样循环只依赖本 trait，单测用 fake 喂样本（无需 SSH server）
pub(crate) trait SampleTransport: Send + Sync {
    /// 执行命令；Ok(stdout, exit_code)。Err(TransportFailure::Channel) 通道打不开（会话断），
    /// Err(TransportFailure::Timeout) 读超时
    fn exec(&self, cmd: &str) -> ExecFuture;
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum TransportFailure {
    Channel,
    Timeout,
}

/// 单轮解析产物：/proc/stat 的 (total, idle) 与 meminfo 的 KB 值
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct RawSample {
    pub cpu: Option<(u64, u64)>,
    pub mem_total_kb: Option<u64>,
    pub mem_avail_kb: Option<u64>,
}

/// 生产传输：russh exec（want_reply=true），单轮总超时 3s
pub(crate) struct SshExecTransport {
    pub handle: Arc<russh::client::Handle<crate::ssh::SquallHandler>>,
}

impl SampleTransport for SshExecTransport {
    fn exec(
        &self,
        cmd: &str,
    ) -> ExecFuture {
        let handle = self.handle.clone();
        let cmd = cmd.to_string();
        Box::pin(async move {
            let fut = async {
                let mut channel = handle.channel_open_session().await.map_err(|_| TransportFailure::Channel)?;
                channel.exec(true, cmd.as_bytes()).await.map_err(|_| TransportFailure::Channel)?;
                let mut stdout = Vec::new();
                let mut exit_code = -1i32;
                let outcome = loop {
                    match tokio::time::timeout(Duration::from_secs(3), channel.wait()).await {
                        Err(_) => break Err(TransportFailure::Timeout),
                        Ok(None) => break Ok(()),
                        Ok(Some(russh::ChannelMsg::Data { ref data })) => {
                            stdout.extend_from_slice(data);
                        }
                        Ok(Some(russh::ChannelMsg::ExitStatus { exit_status })) => {
                            exit_code = exit_status as i32;
                        }
                        // Eof/Close 即数据终结：多数 sshd 不再主动 Close，
                        // 苦等 None 会挂满 3s 超时致样本全弃（阿里云熔断根因，2026-11-10）
                        Ok(Some(russh::ChannelMsg::Eof)) | Ok(Some(russh::ChannelMsg::Close)) => break Ok(()),
                        Ok(Some(_)) => {}
                    }
                };
                // 显式关闭通道（用完即关，D3）：russh Channel 对象 drop 不保证发 CHANNEL_CLOSE，
                // 泄漏通道会在 sshd 侧占并发额度/挂起后续 exec（2026-11-10 阿里云第二轮起全挂疑似根因）
                let _ = channel.close().await;
                match outcome {
                    // 空 stdout + exit 非零（如 macOS 无 /proc）也照常返回：分类交由解析层判 unsupported
                    Ok(()) => Ok((String::from_utf8_lossy(&stdout).into_owned(), exit_code)),
                    Err(f) => Err(f),
                }
            };
            // 通道整体 3s 上限（含打开）
            tokio::time::timeout(Duration::from_secs(3), fut)
                .await
                .unwrap_or(Err(TransportFailure::Timeout))
        })
    }
}

/// 解析 /proc/stat + /proc/meminfo 拼接文本；不可解析返回 None
pub(crate) fn parse_proc(text: &str) -> Option<RawSample> {
    let mut cpu: Option<(u64, u64)> = None;
    let mut mem_total_kb: Option<u64> = None;
    let mut mem_avail_kb: Option<u64> = None;
    for line in text.lines() {
        if let Some(rest) = line.strip_prefix("cpu ") {
            let vals: Vec<u64> = rest.split_whitespace().filter_map(|v| v.parse().ok()).collect();
            if vals.len() >= 4 {
                // idle = idle + iowait（常规口径）；total = 全列求和
                let total: u64 = vals.iter().sum();
                let idle = vals.get(3).copied().unwrap_or(0).saturating_add(vals.get(4).copied().unwrap_or(0));
                cpu = Some((total, idle));
            }
        } else if let Some(v) = line.strip_prefix("MemTotal:") {
            mem_total_kb = v.split_whitespace().next().and_then(|v| v.parse().ok());
        } else if let Some(v) = line.strip_prefix("MemAvailable:") {
            mem_avail_kb = v.split_whitespace().next().and_then(|v| v.parse().ok());
        }
    }
    if cpu.is_none() && (mem_total_kb.is_none() || mem_avail_kb.is_none()) {
        return None;
    }
    Some(RawSample { cpu, mem_total_kb, mem_avail_kb })
}

/// 单个挂载点用量（KB 口径，与 df -Pk 一致）
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct DiskEntry {
    pub mount: String,
    pub fs: String,
    pub total_kb: u64,
    pub avail_kb: u64,
}

/// 解析 `df -Pk` 输出。设备名与挂载点都可能含空格（macOS `map auto_home`、容器长设备名），
/// 因此不按固定下标切：先定位唯一以 `%` 结尾的 Capacity 列，再从右往左取三列数字。
/// 返回（真实块设备优先 + 总量降序，截断到上限；被截断数量）
pub(crate) fn parse_df(text: &str) -> (Vec<DiskEntry>, usize) {
    let mut out: Vec<DiskEntry> = Vec::new();
    for line in text.lines() {
        let tokens: Vec<&str> = line.split_whitespace().collect();
        // 表头（多表混入时会出现多次）直接跳过
        if tokens.is_empty() || tokens[0] == "Filesystem" {
            continue;
        }
        let pct_positions: Vec<usize> = tokens
            .iter()
            .enumerate()
            .filter(|(_, t)| t.ends_with('%') && t[..t.len() - 1].bytes().all(|b| b.is_ascii_digit()))
            .map(|(i, _)| i)
            .collect();
        // 一个都没有（非 df 行）或多个（畸形行）都丢弃
        if pct_positions.len() != 1 {
            continue;
        }
        let c = pct_positions[0];
        if c < 4 || c + 1 >= tokens.len() {
            continue;
        }
        let (Ok(total), Ok(_used), Ok(avail)) = (
            tokens[c - 3].parse::<u64>(),
            tokens[c - 2].parse::<u64>(),
            tokens[c - 1].parse::<u64>(),
        ) else {
            continue;
        };
        let fs = tokens[..c - 3].join(" ");
        let mount = tokens[c + 1..].join(" ");
        // 零容量（macOS devfs / map auto_home）没有展示价值，且会挤占 8 条名额
        if fs.is_empty() || mount.is_empty() || total == 0 {
            continue;
        }
        if out
            .iter()
            .any(|e| e.fs == fs && e.mount == mount && e.total_kb == total && e.avail_kb == avail)
        {
            continue;
        }
        out.push(DiskEntry { mount, fs, total_kb: total, avail_kb: avail });
    }
    out.sort_by(|a, b| {
        is_real_fs(&b.fs)
            .cmp(&is_real_fs(&a.fs))
            .then(b.total_kb.cmp(&a.total_kb))
    });
    let omitted = out.len().saturating_sub(DISK_MAX_ENTRIES);
    out.truncate(DISK_MAX_ENTRIES);
    (out, omitted)
}

/// 真实块设备判定（用于排序优先；虚拟挂载照常展示，只是排在后面）
fn is_real_fs(fs: &str) -> bool {
    fs.starts_with("/dev/") || fs.starts_with("//") || (fs.contains(':') && !fs.starts_with('/'))
}

/// 磁盘事件 payload
fn build_disks_payload(entries: &[DiskEntry], omitted: usize) -> serde_json::Value {
    let disks: Vec<serde_json::Value> = entries
        .iter()
        .map(|d| {
            json!({
                "mount": d.mount,
                "fs": d.fs,
                "total_kb": d.total_kb,
                "avail_kb": d.avail_kb,
            })
        })
        .collect();
    json!({ "disks": disks, "omitted": omitted, "err": serde_json::Value::Null })
}

/// 采样循环是否仍有效（running 且代际匹配）
fn alive(state: &TelemetryState, gen_id: u64) -> bool {
    state.running.load(Ordering::SeqCst) && state.gen_id_counter.load(Ordering::SeqCst) == gen_id
}

/// 会话级采样状态（挂在 Session；close 时置停）
pub(crate) struct TelemetryState {
    pub running: AtomicBool,
    /// 采样代际：每次 start 自增并挂新循环，旧循环见代际不匹配自然退出
    /// （曾只翻 running 标志不重挂任务——loop 退出后 start 复活假象、遥测永久死亡，2026-11-10 review P0）
    pub gen_id_counter: std::sync::atomic::AtomicU64,
    /// CPU 差值基准 (total, idle)；start 时清零，重启后首帧只发内存
    pub last_cpu: Mutex<Option<(u64, u64)>>,
    pub transport: Arc<dyn SampleTransport>,
}

impl TelemetryState {
    pub fn stop(&self) {
        self.running.store(false, Ordering::SeqCst);
    }
}

/// 启动采样（幂等且可复活）：每次调用统一「清基准 + 代际自增 + 挂新循环」——
/// 旧循环（若在）见代际变化自然退出，无双重采样；panic 死亡的循环由守护复位 running 后同样可复活。
/// 调用前保证 session 未关闭（ffi 层校验）；本地 PTY 会话无 transport → Err
pub fn start(session: &Arc<Session>, interval_secs: u32) -> Result<(), ScError> {
    if interval_secs == 0 {
        return Err(ScError::new(codes::INVALID_ARG, "采样间隔须 ≥ 1s"));
    }
    // 首次：取 SSH 传输构造 transport；已有 state 则复用（复活路径不重查 ssh）
    let state = {
        let existing = session.telemetry.lock().unwrap().clone();
        if let Some(state) = existing {
            state
        } else {
            let transport = {
                let ssh = session.ssh.lock().unwrap();
                let handle = ssh.as_ref().map(|s| s.handle.clone());
                handle.map(|handle| Arc::new(SshExecTransport { handle }) as Arc<dyn SampleTransport>)
            };
            let Some(transport) = transport else {
                return Err(ScError::new(codes::INVALID_ARG, "本地会话无遥测通道"));
            };
            let state = Arc::new(TelemetryState {
                running: AtomicBool::new(false),
                gen_id_counter: std::sync::atomic::AtomicU64::new(0),
                last_cpu: Mutex::new(None),
                transport,
            });
            *session.telemetry.lock().unwrap() = Some(state.clone());
            state
        }
    };
    // 统一启动序列：清基准 → 代际+1 → 置活 → 挂循环
    *state.last_cpu.lock().unwrap() = None;
    let gen_id = state.gen_id_counter.fetch_add(1, Ordering::SeqCst) + 1;
    state.running.store(true, Ordering::SeqCst);

    let interval = Duration::from_secs(u64::from(interval_secs));
    let session_inner = session.clone();
    let state_inner = state.clone();
    // 内层：真采样循环（可能 panic）。必须走全局 runtime：FFI 调用来自 Swift 后台线程，
    // 裸 tokio::spawn 在无 reactor 上下文直接 panic（2026-11-10 真机定位）
    let inner = crate::ssh::runtime().spawn(async move {
        run_loop(session_inner, state_inner, gen_id, interval).await;
    });
    // 磁盘采样：独立链路、独立节奏、独立熔断。df 在不可达挂载点上会阻塞到 3s 超时，
    // 拼进主命令会让 CPU/内存一起降级，所以必须与上一条循环完全隔离
    let disk_session = session.clone();
    let disk_state = state.clone();
    let disk_inner = crate::ssh::runtime().spawn(async move {
        run_disk_loop(disk_session, disk_state, gen_id).await;
    });
    let disk_watch_session = session.clone();
    crate::ssh::runtime().spawn(async move {
        if let Err(err) = disk_inner.await
            && err.is_panic()
        {
            // 只让磁盘链路消失：running 是两条循环共用的，置 false 会连坐 CPU/内存静默停采
            disk_watch_session.emit_event("telemetry_disks", &json!({ "err": "panic" }));
        }
    });
    let session_watch = session.clone();
    let state_watch = state.clone();
    // 外层守护：捕获内层 panic（FFI panic_guard 覆盖不到 spawn 任务）；
    // 复位 running 让下次 start 可复活（panic 无人置 false 会卡死复活路径，review P0）
    crate::ssh::runtime().spawn(async move {
        match inner.await {
            Ok(()) => {}
            Err(join_err) if join_err.is_panic() => {
                state_watch.running.store(false, Ordering::SeqCst);
                session_watch.emit_event("telemetry_sample", &json!({ "err": "panic" }));
            }
            Err(_) => {}
        }
    });
    Ok(())
}

/// 停止采样（幂等）
pub fn stop(session: &Session) {
    if let Some(state) = session.telemetry.lock().unwrap().as_ref() {
        state.stop();
    }
}

/// 采样主循环：失败分类见模块注释；running/代际双检（stop 或新 start 后旧循环退出，
/// 在途轮结果丢弃不 emit）
async fn run_loop(session: Arc<Session>, state: Arc<TelemetryState>, gen_id: u64, interval: Duration) {
    let mut fail_streak: u32 = 0;
    // 首拍标志：首轮后短睡 1s 补一拍，立刻建立 CPU 基准（CPU% 需两拍差值；
    // 曾要等满一个间隔才出 CPU，主观「15 秒才出来」）
    let mut warmup = true;
    loop {
        if !alive(&state, gen_id) {
            return;
        }
        let outcome = state.transport.exec(SAMPLE_CMD).await;
        if !alive(&state, gen_id) {
            return; // stop/换代后：在途轮结果丢弃
        }
        match outcome {
            Ok((text, _code)) => {
                let parsed = parse_proc(&text);
                // 部分成功（exit 非零但能解析出有效字段）按成功算：cat 多文件一缺一在
                if parsed.is_none() {
                    session.emit_event("telemetry_sample", &json!({ "err": "unsupported" }));
                    state.stop();
                    return;
                }
                let sample = parsed.expect("上方 is_none 已拦截");
                let payload = build_payload(&state, &sample);
                session.emit_event("telemetry_sample", &payload);
                fail_streak = 0;
            }
            Err(TransportFailure::Channel) => {
                // 通道打开失败分流（spec §7）：会话已关 → closed 退出（尽力而为，
                // 真实路径受 is_closed 抑制，UI 以 session_closed 为准）；未关 → 瞬时失败
                // （sshd MaxSessions 与 SFTP 并发可撞），计入熔断不判死刑（曾一律判死，review P1）
                if session.is_closed() {
                    session.emit_event("telemetry_sample", &json!({ "err": "closed" }));
                    state.stop();
                    return;
                }
                fail_streak += 1;
                if fail_streak >= MAX_FAIL_STREAK {
                    session.emit_event("telemetry_sample", &json!({ "err": "timeout" }));
                    state.stop();
                    return;
                }
            }
            Err(TransportFailure::Timeout) => {
                fail_streak += 1;
                if fail_streak >= MAX_FAIL_STREAK {
                    session.emit_event("telemetry_sample", &json!({ "err": "timeout" }));
                    state.stop();
                    return;
                }
            }
        }
        // 首拍后 1s 补一拍（CPU 基准建立，内存/CPU 双全），此后按间隔节流
        let pause = if warmup { Duration::from_secs(1) } else { interval };
        warmup = false;
        tokio::time::sleep(pause).await;
    }
}


/// 磁盘采样循环：独立节奏（60s）与独立熔断，任何失败都不影响 CPU/内存链路。
/// df 在不可达的 NFS/FUSE 挂载点上会阻塞，单轮由传输层 3s 超时兜住，
/// 连续 3 轮失败只发一次 err 并退出本循环（不触碰 state.running）
async fn run_disk_loop(session: Arc<Session>, state: Arc<TelemetryState>, gen_id: u64) {
    let mut fail_streak: u32 = 0;
    loop {
        if !alive(&state, gen_id) {
            return;
        }
        match state.transport.exec(DISK_CMD).await {
            Ok((text, _code)) => {
                if !alive(&state, gen_id) {
                    return;
                }
                let (entries, omitted) = parse_df(&text);
                if entries.is_empty() {
                    session.emit_event("telemetry_disks", &json!({ "err": "unsupported" }));
                    return;
                }
                session.emit_event("telemetry_disks", &build_disks_payload(&entries, omitted));
                fail_streak = 0;
            }
            Err(TransportFailure::Channel) => {
                if session.is_closed() {
                    return;
                }
                fail_streak += 1;
                if fail_streak >= DISK_MAX_FAIL_STREAK {
                    session.emit_event("telemetry_disks", &json!({ "err": "timeout" }));
                    return;
                }
            }
            Err(TransportFailure::Timeout) => {
                fail_streak += 1;
                if fail_streak >= DISK_MAX_FAIL_STREAK {
                    session.emit_event("telemetry_disks", &json!({ "err": "timeout" }));
                    return;
                }
            }
        }
        tokio::time::sleep(Duration::from_secs(DISK_INTERVAL_SECS)).await;
    }
}
/// 组装 payload：CPU% 与基准差值（基准缺失只发内存）；mem KB → MB
fn build_payload(state: &TelemetryState, sample: &RawSample) -> serde_json::Value {
    let mut payload = json!({
        "cpu_pct": serde_json::Value::Null,
        "mem_used_mb": serde_json::Value::Null,
        "mem_total_mb": serde_json::Value::Null,
        "err": serde_json::Value::Null,
    });
    if let (Some(total_kb), Some(avail_kb)) = (sample.mem_total_kb, sample.mem_avail_kb) {
        payload["mem_total_mb"] = json!(total_kb / 1024);
        payload["mem_used_mb"] = json!(total_kb.saturating_sub(avail_kb) / 1024);
    }
    if let Some((total, idle)) = sample.cpu {
        let mut last = state.last_cpu.lock().unwrap();
        if let Some((lt, li)) = *last {
            // 差值口径：d_total/d_idle 为本轮增量，busy = d_total - d_idle。
            // （曾误用「累计 total-累计 idle」clamp 增量 → 恒 100%，2026-11-10 真机定位）
            let d_total = total.saturating_sub(lt);
            let d_idle = idle.saturating_sub(li);
            if d_total > 0 {
                let busy = d_total.saturating_sub(d_idle);
                let pct = (busy as f64) * 100.0 / (d_total as f64);
                payload["cpu_pct"] = json!((pct * 10.0).round() / 10.0);
            }
        }
        *last = Some((total, idle));
    }
    payload
}

#[cfg(test)]
#[allow(non_snake_case)] // 中文测试名保留可读性（项目惯例，见 tests/bench.rs）
mod tests {
    use super::*;
    use std::collections::VecDeque;
    use std::sync::atomic::AtomicU32;

    /// 喂预设结果的 fake（Outcome 序列耗尽后重复最后一个）
    #[derive(Clone)]
    enum Outcome {
        Ok(String, i32),
        Fail(TransportFailure),
        Panic,
    }

    struct FakeTransport {
        outcomes: Mutex<VecDeque<Outcome>>,
        calls: AtomicU32,
    }

    impl SampleTransport for FakeTransport {
        fn exec(
            &self,
            _cmd: &str,
        ) -> ExecFuture {
            let mut q = self.outcomes.lock().unwrap();
            let outcome = q.pop_front().unwrap_or(Outcome::Fail(TransportFailure::Timeout));
            drop(q);
            self.calls.fetch_add(1, Ordering::SeqCst);
            Box::pin(async move {
                match outcome {
                    Outcome::Ok(text, code) => Ok((text, code)),
                    Outcome::Fail(f) => Err(f),
                    Outcome::Panic => panic!("fake transport panic"),
                }
            })
        }
    }

    const SAMPLE_PROC: &str = "cpu  100 0 100 700 0 0 0 0 0 0\ncpu0 50 0 50 350 0 0 0 0 0 0\nMemTotal: 8388608 kB\nMemAvailable: 4194304 kB\n";
    // cpu total=800 idle=700 → busy=100 → 12.5%

    fn mk_session_with(state: Arc<TelemetryState>) -> Arc<Session> {
        let s = Session::new_shell_state(80, 24);
        *s.telemetry.lock().unwrap() = Some(state);
        s
    }

    fn mk_state(outcomes: Vec<Outcome>) -> (Arc<TelemetryState>, Arc<FakeTransport>) {
        let fake = Arc::new(FakeTransport {
            outcomes: Mutex::new(outcomes.into()),
            calls: AtomicU32::new(0),
        });
        let st = Arc::new(TelemetryState {
            running: AtomicBool::new(true),
            gen_id_counter: std::sync::atomic::AtomicU64::new(1),
            last_cpu: Mutex::new(None),
            transport: fake.clone(),
        });
        (st, fake)
    }

    fn events_of(session: &Arc<Session>) -> Vec<serde_json::Value> {
        session
            .test_pending_events()
            .iter()
            .filter_map(|json| serde_json::from_str::<serde_json::Value>(json).ok())
            .filter(|v| v["type"] == "telemetry_sample")
            .collect()
    }

    #[test]
    fn 测试_parse_proc_正常样本() {
        let s = parse_proc(SAMPLE_PROC).expect("应可解析");
        assert_eq!(s.cpu, Some((900, 700)));
        assert_eq!(s.mem_total_kb, Some(8_388_608));
        assert_eq!(s.mem_avail_kb, Some(4_194_304));
    }

    #[test]
    fn 测试_parse_proc_空与脏输入返回None() {
        assert!(parse_proc("").is_none());
        assert!(parse_proc("garbage\nlines\n").is_none());
        assert!(parse_proc("cpu 1 2\n").is_none()); // cpu 列不足
    }

    #[test]
    fn 测试_parse_proc_部分成功_仅meminfo() {
        // cat 多文件一缺一在：仅 meminfo → cpu None 但样本可用（部分成功按成功算）
        let s = parse_proc("MemTotal: 8388608 kB\nMemAvailable: 4194304 kB\n").expect("应可解析");
        assert_eq!(s.cpu, None);
        assert_eq!(s.mem_total_kb, Some(8_388_608));
    }

    #[test]
    fn 测试_parse_proc_部分成功_仅stat() {
        let s = parse_proc("cpu  100 0 100 700 0 0 0 0 0 0\n").expect("应可解析");
        assert_eq!(s.cpu, Some((900, 700)));
        assert_eq!(s.mem_total_kb, None);
    }

    #[tokio::test]
    async fn 测试_两轮差值正确且首帧只发内存() {
        let (st, _fake) = mk_state(vec![
            Outcome::Ok(SAMPLE_PROC.to_string(), 0),
            // 样本2：total 900→1000（150+0+100+750）、idle 700→750 → d_total=100 d_idle=50 → busy=50 → 50.0%
            Outcome::Ok("cpu  150 0 100 750 0 0 0 0 0 0\nMemTotal: 8388608 kB\nMemAvailable: 4194304 kB\n".into(), 0),
        ]);
        let session = mk_session_with(st.clone());
        run_loop(session.clone(), st.clone(), 1, Duration::from_millis(5)).await;
        let evs = events_of(&session);
        assert_eq!(evs.len(), 3, "两样本 + 耗尽后超时熔断");
        assert!(evs[0]["payload"]["cpu_pct"].is_null(), "首帧无基准只发内存");
        assert_eq!(evs[0]["payload"]["mem_total_mb"], json!(8192));
        assert_eq!(evs[0]["payload"]["mem_used_mb"], json!(4096));
        // 差值正路径（曾为恒真断言，公式 bug 恰好漏网，review P2）：900-800=100 总增量，
        // busy=100-50=50 → 50.0%
        assert_eq!(evs[1]["payload"]["cpu_pct"], json!(50.0));
    }

    #[tokio::test]
    async fn 测试_空输出判unsupported一次即停() {
        let (st, fake) = mk_state(vec![Outcome::Ok(String::new(), 1)]);
        let session = mk_session_with(st.clone());
        run_loop(session.clone(), st.clone(), 1, Duration::from_millis(5)).await;
        let evs = events_of(&session);
        assert_eq!(evs.len(), 1);
        assert_eq!(evs[0]["payload"]["err"], json!("unsupported"));
        assert_eq!(fake.calls.load(Ordering::SeqCst), 1, "unsupported 后不再采样");
    }

    #[tokio::test]
    async fn 测试_连续超时五轮熔断() {
        let (st, fake) = mk_state(vec![Outcome::Fail(TransportFailure::Timeout); 6]);
        let session = mk_session_with(st.clone());
        run_loop(session.clone(), st.clone(), 1, Duration::from_millis(5)).await;
        let evs = events_of(&session);
        assert_eq!(evs.len(), 1);
        assert_eq!(evs[0]["payload"]["err"], json!("timeout"));
        assert_eq!(fake.calls.load(Ordering::SeqCst), 5, "第 5 轮熔断，第 6 轮不发生");
    }

    #[tokio::test]
    async fn 测试_stop后不再发事件() {
        let (st, _fake) = mk_state(vec![Outcome::Ok(SAMPLE_PROC.to_string(), 0)]);
        let session = mk_session_with(st.clone());
        // 预置一次样本事件后 stop，在途轮应被 running 检查拦住
        st.running.store(false, Ordering::SeqCst);
        run_loop(session.clone(), st.clone(), 1, Duration::from_millis(5)).await;
        assert!(events_of(&session).is_empty(), "stop 后循环不应 emit");
    }

    #[tokio::test]
    async fn 测试_熔断退出后可复活恢复采样() {
        // P0 回归：循环退出（timeout 熔断）后 state 残留——start 复活序列
        // （清基准 + 代际+1 + 置活）必须能重挂循环（曾只翻标志不重挂，遥测永久死亡）
        let first_gen: Vec<Outcome> = vec![Outcome::Fail(TransportFailure::Timeout); 5]; // 第一代：熔断退出
        let (st, _fake) = mk_state(first_gen.clone().into_iter()
            .chain(std::iter::once(Outcome::Ok(SAMPLE_PROC.to_string(), 0))) // 第二代：恢复样本
            .collect());
        let session = mk_session_with(st.clone());
        run_loop(session.clone(), st.clone(), 1, Duration::from_millis(5)).await;
        assert!(!st.running.load(Ordering::SeqCst), "熔断后应自停");
        // 模拟 start() 的统一启动序列（非首次路径）
        *st.last_cpu.lock().unwrap() = None;
        let gen_id = st.gen_id_counter.fetch_add(1, Ordering::SeqCst) + 1;
        st.running.store(true, Ordering::SeqCst);
        run_loop(session.clone(), st.clone(), gen_id, Duration::from_millis(5)).await;
        let evs = events_of(&session);
        // 事件序：一代熔断 timeout → 复活后样本（关键断言）→ 二代 fake 耗尽后再熔断
        assert_eq!(evs.len(), 3);
        assert_eq!(evs[0]["payload"]["err"], json!("timeout"));
        assert_eq!(evs[1]["payload"]["mem_total_mb"], json!(8192), "复活后恢复产样本");
    }

    #[tokio::test]
    async fn 测试_transport内panic由守护捕获() {
        let session = Session::new_shell_state(80, 24);
        let fake = Arc::new(FakeTransport {
            outcomes: Mutex::new(VecDeque::from(vec![Outcome::Panic])),
            calls: AtomicU32::new(0),
        });
        let state = Arc::new(TelemetryState {
            running: AtomicBool::new(true),
            gen_id_counter: std::sync::atomic::AtomicU64::new(1),
            last_cpu: Mutex::new(None),
            transport: fake,
        });
        let inner_session = session.clone();
        let inner = tokio::spawn(async move {
            run_loop(inner_session, state, 1, Duration::from_millis(5)).await;
        });
        let watch_session = session.clone();
        let watcher = tokio::spawn(async move {
            if let Err(je) = inner.await {
                #[allow(clippy::collapsible_if)] // 保持两级语义可读
                if je.is_panic() {
                    watch_session.emit_event("telemetry_sample", &json!({ "err": "panic" }));
                }
            }
        });
        let _ = watcher.await;
        let evs = events_of(&session);
        assert_eq!(evs.len(), 1);
        assert_eq!(evs[0]["payload"]["err"], json!("panic"));
    }

    #[test]
    fn 测试_解析df标准行与设备名空格() {
        // 标准 6 列 + macOS automount 的「设备名含空格」行
        // 第三行是 macOS automount（设备名含空格、容量为 0）：解析成功但零容量不占名额
        let text = "Filesystem 1024-blocks Used Available Capacity Mounted on\n\
/dev/sda1 41106432 27246592 13859840 67% /\n\
map auto_home 0 0 0 100% /System/Volumes/Data/home\n";
        let (entries, omitted) = parse_df(text);
        assert_eq!(omitted, 0);
        assert_eq!(entries.len(), 1);
        // 真实块设备优先
        assert_eq!(entries[0].mount, "/");
        assert_eq!(entries[0].fs, "/dev/sda1");
        assert_eq!(entries[0].total_kb, 41106432);
        assert_eq!(entries[0].avail_kb, 13859840);
    }

    #[test]
    fn 测试_解析df设备名含空格且容量非零() {
        let text = "Filesystem 1024-blocks Used Available Capacity Mounted on\n\
map auto_home 1024 0 1024 0% /System/Volumes/Data/home\n";
        let (entries, _) = parse_df(text);
        assert_eq!(entries.len(), 1);
        assert_eq!(entries[0].fs, "map auto_home");
        assert_eq!(entries[0].mount, "/System/Volumes/Data/home");
    }

    #[test]
    fn 测试_解析df挂载点含空格与多表混入() {
        let text = "Filesystem 1024-blocks Used Available Capacity Mounted on\n\
/dev/sdb1 1048576 1024 1047552 1% /mnt/my disk\n\
Filesystem 1024-blocks Used Available Capacity Mounted on\n\
tmpfs 200704 1024 199680 1% /run\n\
bad line without percent\n";
        let (entries, _) = parse_df(text);
        assert_eq!(entries.len(), 2);
        assert_eq!(entries[0].mount, "/mnt/my disk");
        assert_eq!(entries[1].mount, "/run");
    }

    #[test]
    fn 测试_解析df截断与排序() {
        let mut text = String::from("Filesystem 1024-blocks Used Available Capacity Mounted on\n");
        // 12 条虚拟挂载 + 1 条真实块设备：真实优先且总量降序，最多 8 条
        for i in 0..12 {
            text.push_str(&format!("tmpfs {} 0 {} 0% /run/{i}\n", 1000 + i, 1000 + i));
        }
        text.push_str("/dev/big 9999999 1 9999998 1% /data\n");
        let (entries, omitted) = parse_df(&text);
        assert_eq!(entries.len(), 8);
        assert_eq!(omitted, 5);
        assert_eq!(entries[0].mount, "/data");
        assert_eq!(entries[1].mount, "/run/11");
        assert_eq!(entries[7].mount, "/run/5");
    }

    #[test]
    fn 测试_解析df空输出与畸形行() {
        assert!(parse_df("").0.is_empty());
        assert!(parse_df("Filesystem 1024-blocks Used Available Capacity Mounted on\n").0.is_empty());
        // 列数不足
        assert!(parse_df("tmpfs 1 2 3% /x\n").0.is_empty());
        // 数字列非数字
        assert!(parse_df("tmpfs abc 0 0 0% /x\n").0.is_empty());
    }

    #[test]
    fn 测试_start间隔脏值拒绝() {
        let session = Session::new_shell_state(80, 24);
        // 无 SSH 传输的骨架会话：先撞 interval 校验（0 拒绝）
        let err = crate::telemetry::start(&session, 0).unwrap_err();
        assert_eq!(err.code, codes::INVALID_ARG);
    }
}

