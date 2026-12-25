import test from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";

// L10n.ts 依赖 react 上下文；离线单测用最小桩加载真实字典与 makeT。
const reactStubUrl =
  "data:text/javascript," +
  encodeURIComponent(
    [
      "export function createContext(defaultValue) { return { defaultValue }; }",
      "export function useContext(context) { return context.defaultValue; }",
      "export function useMemo(factory) { return factory(); }",
    ].join("\n"),
  );

registerHooks({
  resolve(specifier, context, nextResolve) {
    if (specifier === "react") {
      return { url: reactStubUrl, shortCircuit: true };
    }
    // 源码按打包器习惯省略 .ts 后缀；Node 类型剥离需显式补全。
    if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier)) {
      return nextResolve(`${specifier}.ts`, context);
    }
    return nextResolve(specifier, context);
  },
});

const { makeT } = await import("../src/L10n.ts");
const { CONTRACT_VER, handleSessionClosed } = await import("../src/SshSessionEvents.ts");
const {
  activateAuthKind,
  applyCredentialLoad,
  applyTestEnvelope,
  buildTestBookmark,
  credentialDraftFor,
  editCredential,
  initialCredentialState,
  initialTestView,
  makeDiagnostic,
  parseErrorCode,
  parseTestPort,
  promptMatches,
  savePasswordArg,
  testCredential,
  testCredentialFromForm,
} = await import("../src/SshTest.ts");
const {
  diagnosticCopyText,
  diagnosticDetailLines,
  diagnosticSuggestion,
  diagnosticSummary,
  formatElapsed,
  hostKeyKnownText,
  nodeLine,
  normalizeDiagnostic,
  sanitizeText,
  stageLabel,
} = await import("../src/SshDiagnostics.ts");

const zh = makeT("zh");
const en = makeT("en");

function bookmark(overrides = {}) {
  return {
    id: "b1",
    title: "Host",
    host: "example.com",
    port: 22,
    username: "user",
    authKind: "password",
    category: "",
    tags: [],
    hops: [],
    proxy: "",
    createdAt: 1,
    hasPassword: true,
    ...overrides,
  };
}

function envelope(type, payload, ver = 5) {
  return { ver, type, payload };
}

// MARK: - 端口与测试书签

test("测试端口严格校验：空沿用 22，非空必须是 1 至 65535 的整数", () => {
  assert.deepEqual(parseTestPort(""), { ok: true, port: 22 });
  assert.deepEqual(parseTestPort("   "), { ok: true, port: 22 });
  assert.deepEqual(parseTestPort("22"), { ok: true, port: 22 });
  assert.deepEqual(parseTestPort(" 2222 "), { ok: true, port: 2222 });
  assert.deepEqual(parseTestPort("1"), { ok: true, port: 1 });
  assert.deepEqual(parseTestPort("65535"), { ok: true, port: 65535 });
  for (const bad of ["0", "65536", "abc", "22.5", "-1", "1e2", "0x16", "22a", "+22"]) {
    assert.deepEqual(parseTestPort(bad), { ok: false }, bad);
  }
});

test("测试书签使用本次端口并保留未过滤跳板（空槽、失效引用、重复项）", () => {
  const draft = bookmark({ port: 22, hops: ["", "a", "missing", "a", ""] });
  const built = buildTestBookmark(draft, 2200);
  assert.equal(built.port, 2200);
  assert.deepEqual(built.hops, ["", "a", "missing", "a", ""]);
  // 原草稿不被修改
  assert.equal(draft.port, 22);
  assert.deepEqual(draft.hops, ["", "a", "missing", "a", ""]);
});

test("解析宿主错误码前缀", () => {
  assert.equal(parseErrorCode("7002: 解密失败"), 7002);
  assert.equal(parseErrorCode("1004: 没有匹配的提示"), 1004);
  assert.equal(parseErrorCode("plain error"), undefined);
  assert.equal(parseErrorCode(new Error("7001: 未初始化")), 7001);
  assert.equal(parseErrorCode(undefined), undefined);
});

// MARK: - 凭据状态机（R02、R03）

test("新建草稿无需保存即可测试，主动清空不回退", () => {
  let state = initialCredentialState(null);
  assert.deepEqual(testCredential(state, "password"), { ready: true, value: "" });
  assert.deepEqual(testCredential(state, "key"), { ready: true, value: "" });
  const activation = activateAuthKind(state, null, "password", null);
  assert.equal(activation.load, false);
  state = activation.state;
  assert.equal(credentialDraftFor(state, "password").status, "unsaved");
  assert.deepEqual(testCredential(state, "password"), { ready: true, value: "" });

  state = editCredential(state, "password", "typed");
  assert.deepEqual(testCredential(state, "password"), { ready: true, value: "typed" });
  assert.equal(savePasswordArg(state, bookmark({ id: "" }), "password"), "typed");

  state = editCredential(state, "password", "");
  assert.deepEqual(testCredential(state, "password"), { ready: true, value: "" });
  assert.equal(savePasswordArg(state, bookmark({ id: "" }), "password"), "");
});

test("编辑已有书签：加载中禁止测试，读取成功使用已读值，未编辑保存传 null", () => {
  const saved = bookmark({ hasPassword: true });
  let state = initialCredentialState(saved);
  const activation = activateAuthKind(state, null, "password", saved);
  assert.equal(activation.load, true);
  state = activation.state;
  assert.equal(credentialDraftFor(state, "password").status, "loading");
  assert.deepEqual(testCredential(state, "password"), { ready: false, reason: "loading" });
  assert.deepEqual(testCredentialFromForm("password", "", "loading"), {
    ready: false,
    reason: "loading",
  });

  state = applyCredentialLoad(state, "password", { ok: true, value: "saved-secret" }, true);
  assert.deepEqual(testCredential(state, "password"), { ready: true, value: "saved-secret" });
  assert.equal(savePasswordArg(state, saved, "password"), null);
});

test("空串表示确认未保存，reject 表示读取失败并阻止拨号", () => {
  const saved = bookmark({ hasPassword: true });
  let state = activateAuthKind(initialCredentialState(saved), null, "password", saved).state;
  state = applyCredentialLoad(state, "password", { ok: true, value: "" }, true);
  assert.equal(credentialDraftFor(state, "password").status, "unsaved");
  assert.deepEqual(testCredential(state, "password"), { ready: true, value: "" });
  assert.equal(savePasswordArg(state, saved, "password"), null);

  let failed = activateAuthKind(initialCredentialState(saved), null, "password", saved).state;
  failed = applyCredentialLoad(failed, "password", { ok: false, errorCode: 7002 }, true);
  assert.equal(credentialDraftFor(failed, "password").status, "error");
  assert.deepEqual(testCredential(failed, "password"), {
    ready: false,
    reason: "error",
    code: 7002,
  });
  assert.deepEqual(testCredentialFromForm("password", "", "error", 7002), {
    ready: false,
    reason: "error",
    code: 7002,
  });
  // 未编辑保存仍保留原凭据
  assert.equal(savePasswordArg(failed, saved, "password"), null);
  // 用户重新输入可替代失败旧值
  const retyped = editCredential(failed, "password", "new-secret");
  assert.deepEqual(testCredential(retyped, "password"), { ready: true, value: "new-secret" });
  assert.equal(savePasswordArg(retyped, saved, "password"), "new-secret");
});

test("迟到回填不覆盖新输入，切换方式使在途读取失效", () => {
  const saved = bookmark({ hasPassword: true });
  let state = activateAuthKind(initialCredentialState(saved), null, "password", saved).state;
  const edited = editCredential(state, "password", "typed");
  // 迟到结果被丢弃
  assert.equal(
    applyCredentialLoad(edited, "password", { ok: true, value: "late" }, true),
    edited,
  );
  // 序号失效的结果被丢弃
  assert.equal(
    applyCredentialLoad(state, "password", { ok: true, value: "late" }, false),
    state,
  );

  // 加载中切到私钥：旧方式在途读取失效
  const switched = activateAuthKind(state, "password", "key", saved);
  assert.equal(switched.load, false);
  assert.equal(credentialDraftFor(switched.state, "password").status, "idle");
  assert.equal(credentialDraftFor(switched.state, "key").status, "unsaved");
  // 私钥方式没有已存口令，允许无口令测试
  assert.deepEqual(testCredential(switched.state, "key"), { ready: true, value: "" });

  // 切回原方式：尚未加载则重新读取
  const back = activateAuthKind(switched.state, "key", "password", saved);
  assert.equal(back.load, true);
  assert.equal(credentialDraftFor(back.state, "password").status, "loading");
});

test("切回原方式时保留已加载草稿，不重复读取", () => {
  const saved = bookmark({ hasPassword: true });
  let state = activateAuthKind(initialCredentialState(saved), null, "password", saved).state;
  state = applyCredentialLoad(state, "password", { ok: true, value: "saved-secret" }, true);
  const toKey = activateAuthKind(state, "password", "key", saved);
  assert.equal(toKey.load, false);
  const back = activateAuthKind(toKey.state, "key", "password", saved);
  assert.equal(back.load, false);
  assert.deepEqual(testCredential(back.state, "password"), { ready: true, value: "saved-secret" });
});

test("密码与私钥双向切换：保存按原方式与编辑状态显式写入或保留", () => {
  const saved = bookmark({ authKind: "password", hasPassword: true });
  let state = activateAuthKind(initialCredentialState(saved), null, "password", saved).state;
  state = applyCredentialLoad(state, "password", { ok: true, value: "pw" }, true);

  // 原方式未编辑：保留原凭据
  assert.equal(savePasswordArg(state, saved, "password"), null);

  // 切到私钥并输入口令：显式写入新方式值
  const toKey = activateAuthKind(state, "password", "key", saved);
  const keyEdited = editCredential(toKey.state, "key", "pass");
  assert.equal(savePasswordArg(keyEdited, saved, "key"), "pass");

  // 私钥无口令：显式传空串清除旧密文
  const keyEmpty = editCredential(toKey.state, "key", "");
  assert.equal(savePasswordArg(keyEmpty, saved, "key"), "");

  // 切回原密码方式且未编辑：仍传 null 保留原凭据
  const back = activateAuthKind(keyEdited, "key", "password", saved);
  assert.equal(savePasswordArg(back.state, saved, "password"), null);

  // 切回后修改密码：显式传新值
  const pwEdited = editCredential(back.state, "password", "new-pw");
  assert.equal(savePasswordArg(pwEdited, saved, "password"), "new-pw");

  // 切到 Agent：不携带表单秘密，保存传空串清除旧值
  const toAgent = activateAuthKind(pwEdited, "password", "agent", saved);
  assert.deepEqual(testCredential(toAgent.state, "agent"), { ready: true, value: "" });
  assert.equal(savePasswordArg(toAgent.state, saved, "agent"), "");
  assert.equal(editCredential(toAgent.state, "agent", "ignored"), toAgent.state);
});

test("已保存凭据标记为无值时直接确认未保存，不发起读取", () => {
  const saved = bookmark({ hasPassword: false });
  const activation = activateAuthKind(initialCredentialState(saved), null, "password", saved);
  assert.equal(activation.load, false);
  assert.equal(credentialDraftFor(activation.state, "password").status, "unsaved");
});

// MARK: - 测试事件归约（R05、A5）

test("进度事件更新阶段与节点，请求标识不匹配或终态后忽略", () => {
  const running = { ...initialTestView(), status: "running" };
  const progress = applyTestEnvelope(
    running,
    "req-1",
    12,
    envelope("ssh_test_progress", {
      request_id: "req-1",
      stage: "handshake",
      role: "hop",
      hop_index: 2,
      host: "jump.example",
      port: 2222,
    }),
  );
  assert.equal(progress.changed, true);
  assert.equal(progress.state.stage, "handshake");
  assert.deepEqual(progress.state.node, {
    role: "hop",
    hop_index: 2,
    host: "jump.example",
    port: 2222,
    stage: "handshake",
  });

  const wrongRequest = applyTestEnvelope(
    running,
    "req-1",
    0,
    envelope("ssh_test_progress", { request_id: "req-2", stage: "auth" }),
  );
  assert.equal(wrongRequest.changed, false);

  const finished = { ...initialTestView(), status: "success" };
  const late = applyTestEnvelope(
    finished,
    "req-1",
    0,
    envelope("ssh_test_progress", { request_id: "req-1", stage: "auth" }),
  );
  assert.equal(late.changed, false);
});

test("主机密钥提示携带请求与轮次，应答匹配校验请求、轮次与类型", () => {
  const running = { ...initialTestView(), status: "running" };
  const outcome = applyTestEnvelope(
    running,
    "req-1",
    0,
    envelope("host_key_prompt", {
      request_id: "req-1",
      prompt_id: 3,
      role: "hop",
      hop_index: 1,
      host: "jump.example",
      port: 22,
      key_type: "ssh-ed25519",
      fingerprint: "SHA256:abc",
      known_kind: "changed",
      stage: "host_key",
    }),
  );
  assert.equal(outcome.state.status, "prompt");
  assert.equal(outcome.promptChanged, true);
  const prompt = outcome.state.prompt;
  assert.equal(prompt.kind, "host_key");
  assert.equal(prompt.promptId, 3);
  assert.equal(prompt.knownKind, "changed");
  assert.equal(promptMatches(prompt, "req-1", 3, "host_key_prompt"), true);
  assert.equal(promptMatches(prompt, "req-1", 2, "host_key_prompt"), false);
  assert.equal(promptMatches(prompt, "req-2", 3, "host_key_prompt"), false);
  assert.equal(promptMatches(prompt, "req-1", 3, "auth_prompt"), false);

  // 缺少 prompt_id 的提示不生效
  const invalid = applyTestEnvelope(
    running,
    "req-1",
    0,
    envelope("host_key_prompt", {
      request_id: "req-1",
      host: "jump.example",
      port: 22,
      fingerprint: "SHA256:abc",
    }),
  );
  assert.equal(invalid.changed, false);
});

test("验证码提示保留 echo 与问题顺序，零问题提交空数组有效", () => {
  const running = { ...initialTestView(), status: "running" };
  const multi = applyTestEnvelope(
    running,
    "req-1",
    0,
    envelope("auth_prompt", {
      request_id: "req-1",
      prompt_id: 1,
      role: "target",
      host: "example.com",
      port: 22,
      stage: "auth",
      name: "Keyboard-Interactive",
      instruction: "Enter code",
      prompts: [
        { prompt: "Password:", echo: false },
        { prompt: "OTP:", echo: true },
      ],
    }),
  );
  assert.equal(multi.state.prompt.kind, "auth");
  assert.deepEqual(multi.state.prompt.prompts, [
    { prompt: "Password:", echo: false },
    { prompt: "OTP:", echo: true },
  ]);

  const zero = applyTestEnvelope(
    running,
    "req-1",
    0,
    envelope("auth_prompt", {
      request_id: "req-1",
      prompt_id: 2,
      prompts: [],
    }),
  );
  assert.equal(zero.state.prompt.kind, "auth");
  assert.deepEqual(zero.state.prompt.prompts, []);
  const answered = { ...zero.state, prompt: null, status: "running" };
  for (const prompt_id of [1, 2]) {
    const late = envelope("auth_prompt", { request_id: "req-1", prompt_id, prompts: [] });
    assert.equal(applyTestEnvelope(answered, "req-1", 0, late).changed, false);
  }
});

test("结果事件只接受一次：成功累加准备耗时，失败归一化诊断", () => {
  const running = { ...initialTestView(), status: "running" };
  const ok = applyTestEnvelope(
    running,
    "req-1",
    30,
    envelope("ssh_test_result", { request_id: "req-1", ok: true, elapsed_ms: 120 }),
  );
  assert.equal(ok.state.status, "success");
  assert.deepEqual(ok.state.result, { ok: true, elapsedMs: 150 });

  // 终态后重复结果忽略
  const duplicate = applyTestEnvelope(
    ok.state,
    "req-1",
    30,
    envelope("ssh_test_result", { request_id: "req-1", ok: false, diagnostic: {} }),
  );
  assert.equal(duplicate.changed, false);

  const failed = applyTestEnvelope(
    running,
    "req-1",
    0,
    envelope("ssh_test_result", {
      request_id: "req-1",
      ok: false,
      diagnostic: {
        code: 3002,
        kind: "timeout",
        stage: "handshake",
        role: "target",
        host: "example.com",
        port: 22,
      },
    }),
  );
  assert.equal(failed.state.status, "failure");
  assert.equal(failed.state.result.ok, false);
  assert.equal(failed.state.result.diagnostic.kind, "timeout");

  // 缺失诊断时回退通用失败，不伪造原始消息
  const malformed = applyTestEnvelope(
    running,
    "req-1",
    0,
    envelope("ssh_test_result", { request_id: "req-1", ok: false }),
  );
  assert.equal(malformed.state.status, "failure");
  assert.equal(malformed.state.result.diagnostic.kind, "other");
});

test("提示等待期间收到结果会清空提示，终态后旧提示应答不再匹配", () => {
  const running = { ...initialTestView(), status: "running" };
  const prompted = applyTestEnvelope(
    running,
    "req-1",
    0,
    envelope("host_key_prompt", {
      request_id: "req-1",
      prompt_id: 1,
      role: "target",
      host: "example.com",
      port: 22,
      key_type: "ssh-ed25519",
      fingerprint: "SHA256:abc",
      known_kind: "unknown",
    }),
  ).state;
  assert.equal(prompted.status, "prompt");
  const finished = applyTestEnvelope(
    prompted,
    "req-1",
    0,
    envelope("ssh_test_result", {
      request_id: "req-1",
      ok: false,
      diagnostic: {
        code: 2001,
        kind: "host_key",
        stage: "host_key",
        role: "target",
        rejected: true,
      },
    }),
  );
  assert.equal(finished.changed, true);
  assert.equal(finished.promptChanged, true);
  assert.equal(finished.state.status, "failure");
  assert.equal(finished.state.prompt, null);
  // 终态后旧提示的应答不再匹配
  assert.equal(promptMatches(finished.state.prompt, "req-1", 1, "host_key_prompt"), false);
});

test("未知事件类型与版本不匹配不影响当前测试状态", () => {
  const running = { ...initialTestView(), status: "running" };
  const unknown = applyTestEnvelope(
    running,
    "req-1",
    0,
    envelope("unknown_event", { request_id: "req-1" }),
  );
  assert.equal(unknown.changed, false);
  assert.equal(unknown.state, running);
  assert.equal(CONTRACT_VER, 5);
});

// MARK: - 诊断分类与安全文本（A6、R06）

const DIAGNOSTIC_CASES = [
  { code: 1002, kind: "invalid_config", stage: "config", role: "target" },
  { code: 6002, kind: "key_read", stage: "config", role: "hop", hop_index: 2, key_reason: "notFound" },
  { code: 7002, kind: "credential_read", stage: "config", role: "hop", hop_index: 1 },
  { code: 3001, kind: "dns", stage: "resolve", role: "target", host: "example.com", port: 22 },
  { code: 3001, kind: "refused", stage: "connect", role: "target", host: "example.com", port: 22 },
  { code: 3001, kind: "unreachable", stage: "connect", role: "target", host: "example.com", port: 22 },
  { code: 3002, kind: "timeout", stage: "handshake", role: "target", host: "example.com", port: 22 },
  { code: 3001, kind: "proxy", stage: "proxy", role: "proxy", host: "proxy.example", port: 1080 },
  { code: 3001, kind: "forward", stage: "forward", role: "hop", hop_index: 1, host: "jump.example", port: 22 },
  { code: 3001, kind: "key_exchange", stage: "handshake", role: "target" },
  { code: 3001, kind: "handshake", stage: "handshake", role: "target" },
  { code: 3001, kind: "host_key", stage: "host_key", role: "target", known_kind: "changed" },
  { code: 2001, kind: "host_key", stage: "host_key", role: "target", rejected: true },
  { code: 2001, kind: "auth_rejected", stage: "auth", role: "target", auth_method: "password" },
  { code: 2001, kind: "agent", stage: "auth", role: "target", agent_reason: "unavailable" },
  { code: 2001, kind: "agent", stage: "auth", role: "target", agent_reason: "enumeration" },
  { code: 2001, kind: "agent", stage: "auth", role: "target", agent_reason: "no_identity" },
  { code: 2001, kind: "agent", stage: "auth", role: "target", agent_reason: "sign_failed" },
  { code: 2001, kind: "rsa_sha2", stage: "auth", role: "target" },
  { code: 2001, kind: "auth_failed", stage: "auth", role: "target" },
  { code: 2002, kind: "key_format", stage: "auth", role: "target" },
  { code: 2003, kind: "key_passphrase_required", stage: "auth", role: "target" },
  { code: 2004, kind: "key_decrypt", stage: "auth", role: "target" },
  { code: 9001, kind: "other", stage: "config", role: "target" },
];

test("所有诊断原因在中英文下均有摘要、建议与详情，且不残留字典键名", () => {
  for (const raw of DIAGNOSTIC_CASES) {
    for (const t of [zh, en]) {
      const summary = diagnosticSummary(raw, t);
      const suggestion = diagnosticSuggestion(raw, t);
      assert.ok(summary && !summary.startsWith("sshTest.") && !summary.startsWith("ssh."), summary);
      assert.ok(suggestion && !suggestion.startsWith("sshTest."), suggestion);
      const lines = diagnosticDetailLines(raw, t);
      assert.ok(lines.length >= 3);
      for (const [label, value] of lines) {
        assert.ok(label && !label.startsWith("sshTest."), label);
        assert.ok(value && !value.startsWith("sshTest."), value);
      }
      const copy = diagnosticCopyText(raw, t);
      assert.ok(copy.includes(summary));
      assert.ok(copy.includes(suggestion));
    }
  }
});

test("诊断按证据区分原因，不推断服务器未披露的信息", () => {
  const authRejected = makeDiagnostic({
    code: 2001,
    kind: "auth_rejected",
    stage: "auth",
    role: "target",
  });
  assert.equal(diagnosticSummary(authRejected, zh), "服务器拒绝了身份认证");
  assert.equal(diagnosticSummary(authRejected, en), "The server rejected authentication");

  const authFailed = makeDiagnostic({
    code: 2001,
    kind: "auth_failed",
    stage: "auth",
    role: "target",
  });
  assert.equal(diagnosticSummary(authFailed, zh), "身份认证未通过");
  assert.equal(diagnosticSummary(authFailed, en), "Authentication failed");

  const agentUnavailable = makeDiagnostic({
    code: 2001,
    kind: "agent",
    stage: "auth",
    role: "target",
    agent_reason: "unavailable",
  });
  assert.equal(diagnosticSummary(agentUnavailable, zh), "SSH Agent 服务不可用");
  assert.equal(diagnosticSummary(agentUnavailable, en), "SSH Agent service is unavailable");

  const timeout = makeDiagnostic({
    code: 3002,
    kind: "timeout",
    stage: "handshake",
    role: "target",
  });
  assert.equal(diagnosticSummary(timeout, zh), "连接超时（SSH 握手）");
  assert.equal(diagnosticSummary(timeout, en), "Connection timed out (SSH handshake)");

  const rsa = makeDiagnostic({ code: 2001, kind: "rsa_sha2", stage: "auth", role: "target" });
  assert.equal(diagnosticSummary(rsa, zh), zh("ssh.rsaSha2Unsupported"));
  assert.equal(diagnosticSummary(rsa, en), en("ssh.rsaSha2Unsupported"));

  const keyRead = makeDiagnostic({
    code: 6002,
    kind: "key_read",
    stage: "config",
    role: "hop",
    hop_index: 2,
    key_reason: "notFound",
  });
  assert.equal(diagnosticSummary(keyRead, zh), "找不到跳板机的私钥文件。请检查书签中的路径。");

  const credentialHop = makeDiagnostic({
    code: 7002,
    kind: "credential_read",
    stage: "config",
    role: "hop",
    hop_index: 3,
  });
  assert.equal(diagnosticSummary(credentialHop, zh), "无法读取跳板 3 已保存的凭据，请修正对应书签");
  assert.equal(
    diagnosticSummary(credentialHop, en),
    "Could not read the saved credential for jump host 3. Fix its bookmark.",
  );
  assert.equal(
    diagnosticSuggestion(credentialHop, zh),
    "请修正对应书签中保存的凭据后再测试",
  );

  const credentialTarget = makeDiagnostic({
    code: 7001,
    kind: "credential_read",
    stage: "config",
    role: "target",
  });
  assert.equal(diagnosticSummary(credentialTarget, zh), "无法读取已保存的凭据，请重新输入");
  assert.equal(diagnosticSuggestion(credentialTarget, zh), "请重新输入当前凭据后再测试");

  const hostKeyRejected = makeDiagnostic({
    code: 2001,
    kind: "host_key",
    stage: "host_key",
    role: "target",
    rejected: true,
  });
  assert.equal(diagnosticSummary(hostKeyRejected, zh), "本次主机密钥校验未通过（已拒绝）");
  assert.equal(diagnosticSummary(hostKeyRejected, en), "Host key verification failed (rejected)");
  assert.equal(hostKeyKnownText("changed", zh), "主机密钥与已知记录不一致，请先核实新指纹");
  assert.equal(hostKeyKnownText("conflict", en), "The host key conflicts with another record. Verify the fingerprint first.");
});

test("节点、阶段与耗时按中英文渲染", () => {
  assert.equal(stageLabel("handshake", zh), "SSH 握手");
  assert.equal(stageLabel("handshake", en), "SSH handshake");
  assert.equal(stageLabel("unknown-stage", zh), "连接");
  assert.equal(nodeLine({ role: "target", host: "example.com", port: 22 }, zh), "目标主机 · example.com:22");
  assert.equal(nodeLine({ role: "hop", hop_index: 2, host: "jump.example", port: 2222 }, en), "Jump host 2 · jump.example:2222");
  assert.equal(nodeLine({ role: "proxy" }, zh), "代理");
  assert.equal(formatElapsed(420, zh), "420 毫秒");
  assert.equal(formatElapsed(420, en), "420 ms");
  assert.equal(formatElapsed(1234, zh), "1.23 秒");
  assert.equal(formatElapsed(1234, en), "1.23 s");
});

test("详情与复制文本只包含实际存在的安全字段，并清除控制字符", () => {
  const diagnostic = makeDiagnostic({
    code: 3002,
    kind: "timeout",
    stage: "handshake",
    role: "hop",
    hop_index: 2,
    host: "jump.example",
    port: 2222,
    detail: "handshake\u0000 stalled\u001b[31m",
  });
  const lines = diagnosticDetailLines(diagnostic, zh);
  const labels = lines.map(([label]) => label);
  assert.ok(labels.includes("阶段"));
  assert.ok(labels.includes("节点"));
  assert.ok(labels.includes("主机"));
  assert.ok(labels.includes("端口"));
  assert.ok(labels.includes("错误码"));
  assert.ok(labels.includes("详情"));
  // 未提供的字段不伪造
  assert.ok(!labels.includes("认证方式"));
  assert.ok(!labels.includes("密钥原因"));
  assert.ok(!labels.includes("Agent 原因"));
  assert.ok(!labels.includes("主机密钥"));
  assert.ok(!labels.includes("用户拒绝"));

  const detailValue = lines.find(([label]) => label === "详情")[1];
  assert.equal(detailValue, "handshake stalled [31m");
  assert.equal(sanitizeText("a\u0000b\u001fc\u007fd"), "a b c d");

  const copy = diagnosticCopyText(diagnostic, zh);
  assert.ok(copy.includes("连接超时（SSH 握手）"));
  assert.ok(copy.includes("跳板 2"));
  assert.ok(copy.includes("jump.example"));
  assert.ok(copy.includes("2222"));
  assert.ok(copy.includes("3002"));
  assert.ok(!copy.includes("\u0000"));
  assert.ok(!copy.includes("\u001b"));
});

test("normalizeDiagnostic 校验必要字段并保留合法可选字段", () => {
  assert.equal(normalizeDiagnostic(null), undefined);
  assert.equal(normalizeDiagnostic({ code: 3001, kind: "dns", stage: "resolve" }), undefined);
  const normalized = normalizeDiagnostic({
    code: 2001,
    kind: "agent",
    stage: "auth",
    role: "target",
    agent_reason: "no_identity",
    hop_index: 0,
    port: 70000,
    host: "example.com",
    detail: "line\nbreak",
  });
  assert.deepEqual(normalized, {
    code: 2001,
    kind: "agent",
    stage: "auth",
    role: "target",
    agent_reason: "no_identity",
    host: "example.com",
    detail: "line break",
  });
});

// MARK: - 正式连接关闭事件（T10、A8）

function runClosed(overrides = {}, lang = zh) {
  const actions = [];
  handleSessionClosed(
    {
      reason: "error",
      code: 2001,
      message: "原始消息 SECRET_RAW",
      keyConnectionKind: "ssh",
      retryConnectionKind: "ssh",
      autoReconnect: true,
      inFlight: false,
      attempt: 0,
      t: lang,
      ...overrides,
    },
    {
      reportClosed: (detail) => actions.push(["report", detail]),
      cleanup: () => actions.push(["cleanup"]),
      abandon: (toastText) => actions.push(["abandon", toastText]),
      scheduleReconnect: (attempt) => actions.push(["schedule", attempt]),
    },
  );
  return actions;
}

test("第 5 版正式关闭事件消费诊断分类并保留认证停止重试", () => {
  const diagnostic = {
    code: 2001,
    kind: "auth_rejected",
    stage: "auth",
    role: "target",
    host: "example.com",
    port: 22,
  };
  assert.deepEqual(runClosed({ diagnostic }, zh), [
    ["report", "服务器拒绝了身份认证"],
    ["cleanup"],
    ["abandon", "服务器拒绝了身份认证，已停止重连"],
  ]);
  assert.deepEqual(runClosed({ diagnostic }, en), [
    ["report", "The server rejected authentication"],
    ["cleanup"],
    ["abandon", "The server rejected authentication; retries stopped"],
  ]);
  // 不泄露原始消息
  assert.ok(!JSON.stringify(runClosed({ diagnostic }, zh)).includes("SECRET_RAW"));
});

test("Agent 不可用和主机密钥拒绝只改变提示文案，重试仍由错误码决定", () => {
  const agent = {
    code: 3001,
    kind: "agent",
    stage: "auth",
    role: "target",
    agent_reason: "unavailable",
  };
  assert.deepEqual(runClosed({ code: 3001, diagnostic: agent }, zh), [
    ["report", "SSH Agent 服务不可用"],
    ["cleanup"],
    ["schedule", 1],
  ]);

  const hostKey = {
    code: 3001,
    kind: "host_key",
    stage: "host_key",
    role: "target",
    rejected: true,
  };
  assert.deepEqual(runClosed({ code: 3001, diagnostic: hostKey }, zh), [
    ["report", "本次主机密钥校验未通过（已拒绝）"],
    ["cleanup"],
    ["schedule", 1],
  ]);
});

test("网络阶段诊断保留原重连调度，超时显示实际阶段", () => {
  const timeout = {
    code: 3002,
    kind: "timeout",
    stage: "handshake",
    role: "target",
    host: "example.com",
    port: 22,
  };
  assert.deepEqual(runClosed({ code: 3002, diagnostic: timeout }, zh), [
    ["report", "连接超时（SSH 握手）"],
    ["cleanup"],
    ["schedule", 1],
  ]);
  assert.deepEqual(runClosed({ code: 3002, diagnostic: timeout, inFlight: true, attempt: 2 }, en), [
    ["report", "Connection timed out (SSH handshake)"],
    ["cleanup"],
    ["schedule", 3],
  ]);
});

test("旧版无诊断字段的关闭事件沿用原提示与重试行为", () => {
  assert.deepEqual(runClosed({ code: 2001, message: "公钥认证被拒绝" }, zh), [
    ["report", zh("pane.closedWith", "error", "公钥认证被拒绝")],
    ["cleanup"],
    ["abandon", zh("ssh.reconnect.authFailed")],
  ]);
  assert.deepEqual(runClosed({ code: 3002, message: "临时故障" }, zh), [
    ["report", zh("pane.closedWith", "error", "临时故障")],
    ["cleanup"],
    ["schedule", 1],
  ]);
});

test("normal 退出码即使携带诊断也不按认证失败处理且不重试", () => {
  const diagnostic = {
    code: 2001,
    kind: "auth_rejected",
    stage: "auth",
    role: "target",
  };
  for (const inFlight of [false, true]) {
    assert.deepEqual(
      runClosed({ reason: "normal", code: 2001, message: "exit", diagnostic, inFlight }, zh),
      [
        ["report", undefined],
        ["cleanup"],
        ["abandon", undefined],
      ],
    );
  }
});
