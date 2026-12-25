//! 从 C 接口驱动一次性回环服务，独立核实认证边界和对端断开。
use russh::keys::ssh_key::private::Ed25519Keypair;
use russh::server::{self, Auth};
use serde_json::{Value, json};
use squall_core::error::{ScResult, codes};
use squall_core::ffi::*;
use squall_core::ssh::runtime;
use std::ffi::{CString, c_char, c_void};
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::mpsc::{UnboundedReceiver, UnboundedSender, unbounded_channel};
use tokio::time::timeout;

const LIMIT: Duration = Duration::from_secs(5);

fn code(mut result: ScResult) -> i32 {
    sc_result_free(&mut result);
    result.code
}

extern "C" fn receive(user: *mut c_void, text: *const c_char, len: usize) {
    // 安全：测试请求在关闭返回前一直持有发送端，事件字节只在回调内借用。
    let sender = unsafe { &*user.cast::<UnboundedSender<Vec<u8>>>() };
    // 安全：核心在本次调用期间提供连续的事件字节。
    let bytes = unsafe { std::slice::from_raw_parts(text.cast::<u8>(), len) };
    let _ = sender.send(bytes.to_vec());
}

struct Request {
    id: CString,
    sender: Box<UnboundedSender<Vec<u8>>>,
    events: UnboundedReceiver<Vec<u8>>,
}

impl Request {
    fn start(name: &str, cfg: Value) -> Self {
        let (tx, events) = unbounded_channel();
        let id = CString::new(name).unwrap();
        let mut req = Self { id, sender: Box::new(tx), events };
        let data = CString::new(format!("{cfg}")).unwrap();
        let user = std::ptr::from_mut(req.sender.as_mut()).cast();
        assert_eq!(code(sc_ssh_test_start(req.id.as_ptr(), data.as_ptr(), Some(receive), user)), 0);
        assert_eq!(code(sc_ssh_test_start(req.id.as_ptr(), data.as_ptr(), Some(receive), user)), codes::INVALID_ARG);
        req
    }

    async fn next(&mut self, expected: &str) -> Value {
        timeout(LIMIT, async {
            loop {
                let bytes = self.events.recv().await.unwrap();
                let event: Value = serde_json::from_slice(&bytes).unwrap();
                assert_eq!(event["ver"], 5);
                let p = &event["payload"];
                assert_eq!(p["request_id"], self.id.to_str().unwrap());
                assert!(!format!("{event}").contains("secret-marker"));
                // 设置 SQUALL_VERIFY_SCHEMA 时输出信封，供外部 jsonschema 校验（T10）。
                if std::env::var_os("SQUALL_VERIFY_SCHEMA").is_some() {
                    println!("测试信封 {event}");
                }
                if event["type"] == "ssh_test_progress" {
                    assert!(p["stage"].is_string() && p["role"].is_string());
                    continue;
                }
                assert_eq!(event["type"], expected, "{event}");
                return p.clone();
            }
        }).await.expect("未收到预期事件")
    }

    fn confirm(&self, prompt: u64, accept: bool) -> i32 {
        code(sc_ssh_test_confirm_host_key(self.id.as_ptr(), prompt, accept))
    }

    fn answer(&self, prompt: u64, values: &str) -> i32 {
        code(sc_ssh_test_answer(self.id.as_ptr(), prompt, CString::new(values).unwrap().as_ptr()))
    }

    fn close(&self) {
        assert_eq!(code(sc_ssh_test_close(self.id.as_ptr())), 0);
    }
}

impl Drop for Request {
    fn drop(&mut self) {
        self.close();
    }
}

fn node(port: u16) -> Value {
    let path = std::env::temp_dir().join(format!("squall-test-{}-{port}", std::process::id()));
    json!({"host":"127.0.0.1", "username":"test", "port":port, "known_hosts_path":path,
           "auth":{"Password":{"password":"secret-marker"}}})
}

fn config(port: u16, hops: &[u16], budget: u64) -> Value {
    let mut target = node(port);
    target["hops"] = Value::Array(hops.iter().copied().map(node).collect());
    json!({"kind":"ssh", "ssh":target, "ssh_ready_timeout":budget})
}

async fn listen() -> (TcpListener, u16) {
    let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
    let port = listener.local_addr().unwrap().port();
    (listener, port)
}

async fn wait_for_exchange(listener: &TcpListener) -> TcpStream {
    timeout(LIMIT, async {
        let (mut stream, _) = listener.accept().await.unwrap();
        stream.write_all(b"SSH-2.0-SquallTest\r\n").await.unwrap();
        while stream.read_u8().await.unwrap() != b'\n' {}
        let mut packet = [0; 6];
        stream.read_exact(&mut packet).await.unwrap();
        assert_eq!(packet[5], 20, "客户端应已发送密钥交换请求");
        stream
    }).await.unwrap()
}

async fn disconnected(mut stream: TcpStream) {
    let result = timeout(LIMIT, stream.read_to_end(&mut Vec::new())).await.expect("底层连接未断开");
    if let Err(err) = result {
        assert_eq!(err.kind(), std::io::ErrorKind::ConnectionReset);
    }
}

#[tokio::test]
async fn 版本交换后停止或超时均断开连接() {
    for stop in [true, false] {
        let (listener, port) = listen().await;
        let mut req = Request::start(if stop { "stop" } else { "expiry" }, config(port, &[], if stop { 30000 } else { 500 }));
        let stream = wait_for_exchange(&listener).await;
        if stop {
            req.close();
        } else {
            let result = req.next("ssh_test_result").await;
            assert_eq!(result["diagnostic"]["code"], codes::TIMEOUT);
            assert_eq!(result["diagnostic"]["stage"], "handshake");
        }
        disconnected(stream).await;
        req.close();
        assert_eq!(req.confirm(1, true), codes::ANSWER_WITHOUT_PROMPT);
        while let Ok(event) = req.events.try_recv() {
            assert_eq!(serde_json::from_slice::<Value>(&event).unwrap()["type"], "ssh_test_progress");
        }
    }
}

#[derive(Default)]
struct Counts {
    auth: AtomicUsize,
    channels: AtomicUsize,
    forwards: AtomicUsize,
}

struct Peer {
    counts: Arc<Counts>,
    forward_to: Option<u16>,
    interactive: bool,
}

impl server::Handler for Peer {
    type Error = russh::Error;

    async fn auth_password(&mut self, _: &str, password: &str) -> Result<Auth, Self::Error> {
        self.counts.auth.fetch_add(1, Ordering::Relaxed);
        Ok(if self.interactive || password != "secret-marker" { Auth::reject() } else { Auth::Accept })
    }

    async fn auth_keyboard_interactive<'a>(&'a mut self, _: &str, _: &str, response: Option<server::Response<'a>>) -> Result<Auth, Self::Error> {
        let prompts = match response {
            None => vec![],
            Some(answers) => {
                let values: Vec<_> = answers.collect();
                if !values.is_empty() {
                    return Ok(if values.len() == 2 && values[0].as_ref() == b"one" && values[1].as_ref() == b"two" { Auth::Accept } else { Auth::reject() });
                }
                vec![("账号".into(), true), ("验证码".into(), false)]
            }
        };
        Ok(Auth::Partial { name: "验证".into(), instructions: "请确认".into(), prompts: prompts.into() })
    }

    async fn channel_open_session(&mut self, _: russh::Channel<server::Msg>, _reply: server::ChannelOpenHandle, _: &mut server::Session) -> Result<(), Self::Error> {
        self.counts.channels.fetch_add(1, Ordering::Relaxed);
        Ok(())
    }

    async fn channel_open_direct_tcpip(&mut self, channel: russh::Channel<server::Msg>, host: &str, port: u32, _: &str, _: u32, reply: server::ChannelOpenHandle, _: &mut server::Session) -> Result<(), Self::Error> {
        assert_eq!(host, "127.0.0.1");
        assert_eq!(self.forward_to.map(u32::from), Some(port));
        let mut tcp = TcpStream::connect(("127.0.0.1", self.forward_to.unwrap())).await.unwrap();
        self.counts.forwards.fetch_add(1, Ordering::Relaxed);
        reply.accept().await;
        runtime().spawn(async move {
            let _ = tokio::io::copy_bidirectional(&mut tcp, &mut channel.into_stream()).await;
        });
        Ok(())
    }
}

async fn peer(forward_to: Option<u16>, interactive: bool) -> (u16, Arc<Counts>, tokio::task::JoinHandle<()>) {
    let (listener, port) = listen().await;
    let counts = Arc::new(Counts::default());
    let handler = Peer { counts: counts.clone(), forward_to, interactive };
    let server = runtime().spawn(async move {
        let (socket, _) = listener.accept().await.unwrap();
        let config = server::Config {
            keys: vec![Ed25519Keypair::from_seed(&rand::random()).into()],
            auth_rejection_time: Duration::ZERO,
            ..Default::default()
        };
        let session = server::run_stream(Arc::new(config), socket, handler).await.unwrap();
        let _ = session.await;
    });
    (port, counts, server)
}

#[tokio::test]
async fn 中间跳板握手时停止关闭所有传输() {
    let (listener, middle) = listen().await;
    let (first, counts, server) = peer(Some(middle), false).await;
    let (target, port) = listen().await;
    let mut req = Request::start("middle", config(port, &[first, middle], 30000));
    let host = req.next("host_key_prompt").await;
    assert_eq!(host["hop_index"], 1);
    assert_eq!(req.confirm(host["prompt_id"].as_u64().unwrap(), true), 0);
    let stream = wait_for_exchange(&listener).await;
    req.close();
    disconnected(stream).await;
    timeout(LIMIT, server).await.unwrap().unwrap();
    assert_eq!(counts.auth.load(Ordering::Relaxed), 1);
    assert_eq!(counts.forwards.load(Ordering::Relaxed), 1);
    assert!(timeout(Duration::from_millis(50), target.accept()).await.is_err());
}

#[tokio::test]
async fn 多跳提示逐轮消费且认证后不请求终端() {
    let (target, target_counts, end) = peer(None, true).await;
    let (hop, hop_counts, upstream) = peer(Some(target), false).await;
    let mut req = Request::start("interactive", config(target, &[hop], 3000));
    let first = req.next("host_key_prompt").await["prompt_id"].as_u64().unwrap();
    assert_eq!(req.confirm(first, true), 0);
    let second = req.next("host_key_prompt").await["prompt_id"].as_u64().unwrap();
    assert!(second > first);
    assert_ne!(req.confirm(first, false), 0);
    assert_ne!(req.confirm(first, true), 0);
    assert_ne!(req.answer(second, "[]"), 0);
    assert_eq!(req.confirm(second, true), 0);
    assert_ne!(req.confirm(second, true), 0);
    let empty = req.next("auth_prompt").await;
    assert_eq!(empty["prompts"], json!([]));
    let round = empty["prompt_id"].as_u64().unwrap();
    assert_eq!(req.answer(round, "[]"), 0);
        // 人工等待超过 3000 毫秒网络预算：不计入网络超时，但计入总耗时。
        tokio::time::sleep(Duration::from_millis(3400)).await;
    let next = req.next("auth_prompt").await;
    let current = next["prompt_id"].as_u64().unwrap();
    assert_ne!(req.answer(round, "[]"), 0);
    assert_ne!(req.answer(current, "[]"), 0);
    assert_ne!(req.confirm(current, true), 0);
    assert_eq!(req.answer(current, r#"["one","two"]"#), 0);
    let result = req.next("ssh_test_result").await;
    assert_eq!(result["ok"], true, "{result}");
        assert!(result["elapsed_ms"].as_u64().unwrap() >= 3400, "人工等待应计入耗时");
    timeout(LIMIT, end).await.unwrap().unwrap();
    timeout(LIMIT, upstream).await.unwrap().unwrap();
    req.close();
    assert!(req.events.try_recv().is_err());
    for (port, counts) in [(target, target_counts), (hop, hop_counts)] {
        assert_eq!(counts.channels.load(Ordering::Relaxed), 0);
        assert_eq!(counts.auth.load(Ordering::Relaxed), 1);
        assert!(!std::path::Path::new(node(port)["known_hosts_path"].as_str().unwrap()).exists());
    }
}

#[tokio::test]
async fn 代理响应拒绝或握手停止均回收且不回传原文() {
    for reject in [true, false] {
        let (listener, port) = listen().await;
        let mut cfg = config(22, &[], 3000);
        cfg["ssh"]["proxy"] = json!(format!("http://127.0.0.1:{port}"));
        let mut req = Request::start("proxy", cfg);
        let (mut stream, _) = timeout(LIMIT, listener.accept()).await.unwrap().unwrap();
        timeout(LIMIT, async {
            let mut header = Vec::new();
            while !header.ends_with(b"\r\n\r\n") {
                header.push(stream.read_u8().await.unwrap());
                assert!(header.len() < 1024);
            }
            assert!(header.starts_with(b"CONNECT 127.0.0.1:22 "));
        }).await.unwrap();
        if reject {
            stream.write_all(b"HTTP/1.1 403 secret-marker\r\n\r\n").await.unwrap();
            let result = req.next("ssh_test_result").await;
            assert_eq!(result["diagnostic"]["role"], "proxy");
            assert_eq!(result["diagnostic"]["stage"], "proxy");
            assert_eq!(result["diagnostic"]["port"], port);
        } else {
            stream.write_all(b"HTTP/1.1 200 OK\r\n\r\nSSH-2.0-Test\r\n").await.unwrap();
            timeout(LIMIT, async {
                while stream.read_u8().await.unwrap() != b'\n' {}
                let mut packet = [0; 6];
                stream.read_exact(&mut packet).await.unwrap();
                assert_eq!(packet[5], 20);
            }).await.unwrap();
            req.close();
        }
        disconnected(stream).await;
    }
}
