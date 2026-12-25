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
const { handleSessionClosed, keyErrorText } = await import("../src/SshSessionEvents.ts");

const zh = makeT("zh");
const en = makeT("en");

const PRIVATE_KEY_CASES = [
  {
    code: 2002,
    zh: "私钥格式不受支持或文件已损坏",
    en: "The private key format is unsupported or the file is damaged.",
  },
  {
    code: 2003,
    zh: "请输入私钥口令",
    en: "Enter the private key passphrase.",
  },
  {
    code: 2004,
    zh: "私钥解密失败，请检查口令和文件",
    en: "Could not decrypt the private key. Check the passphrase and file.",
  },
];

/// 统一记录生产处理器发出的上报、清理、放弃与重连调度动作（含顺序）。
function runClosed(overrides = {}, lang = zh) {
  const actions = [];
  handleSessionClosed(
    {
      reason: "error",
      code: 2002,
      message: "私钥解析失败 SECRET_KEY_MATERIAL",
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

test("2002-2004 仅由异步 error 事件按整数码映射，同步 keyErrorText 不识别新码", () => {
  for (const item of PRIVATE_KEY_CASES) {
    // 新错误码只来自异步 session_closed，同步建连失败映射不再识别。
    assert.equal(keyErrorText(`${item.code}: 解析失败 SECRET_KEY_MATERIAL`, zh), undefined);
    assert.equal(keyErrorText(`${item.code}: 解析失败 SECRET_KEY_MATERIAL`, en), undefined);
    // 异步处理器按整数码取中英文文案，忽略原始消息。
    assert.deepEqual(runClosed({ code: item.code, message: "SECRET_KEY_MATERIAL" }, zh), [
      ["report", undefined],
      ["cleanup"],
      ["abandon", item.zh],
    ]);
    assert.deepEqual(runClosed({ code: item.code, message: "SECRET_KEY_MATERIAL" }, en), [
      ["report", undefined],
      ["cleanup"],
      ["abandon", item.en],
    ]);
  }
});

test("保留 RSA 2001 精确匹配与宿主 6002 私钥路径提示", () => {
  assert.equal(
    keyErrorText("2001: 服务器不支持 RSA SHA-2 签名", zh),
    zh("ssh.rsaSha2Unsupported"),
  );
  assert.equal(
    keyErrorText("2001: 服务器不支持 RSA SHA-2 签名", en),
    en("ssh.rsaSha2Unsupported"),
  );
  assert.equal(keyErrorText("2001: 公钥认证被拒绝", zh), undefined);
  assert.equal(
    keyErrorText("6002: private_key:hop:notFound", zh),
    "找不到跳板机的私钥文件。请检查书签中的路径。",
  );
  assert.equal(
    keyErrorText("6002: private_key:target:empty", en),
    "The private key path for the target host is empty. Enter the file path in its bookmark.",
  );
  assert.equal(keyErrorText("6002: private_key:target:empty:extra", zh), undefined);
});

for (const item of PRIVATE_KEY_CASES) {
  for (const inFlight of [false, true]) {
    const phase = inFlight ? "重连中" : "首连";
    test(`${phase}收到 reason=error code=${item.code} 时侧栏明细留空且只清理、放弃一次`, () => {
      const actions = runClosed(
        {
          code: item.code,
          inFlight,
          attempt: inFlight ? 2 : 0,
          message: `私钥解析失败 SECRET_KEY_MATERIAL-${item.code}`,
        },
        zh,
      );
      assert.deepEqual(actions, [
        ["report", undefined],
        ["cleanup"],
        ["abandon", item.zh],
      ]);
      const serialized = JSON.stringify(actions);
      assert.ok(!serialized.includes("SECRET_KEY_MATERIAL"));
      assert.ok(!serialized.includes("ssh."));
      assert.ok(!serialized.includes("私钥解析失败"));
    });
  }
}

test("英文提示在首连与重连中均按码映射且不追加通用认证失败提示", () => {
  for (const item of PRIVATE_KEY_CASES) {
    for (const inFlight of [false, true]) {
      const actions = runClosed(
        {
          code: item.code,
          inFlight,
          attempt: inFlight ? 1 : 0,
          message: "hidden details",
        },
        en,
      );
      assert.deepEqual(actions, [
        ["report", undefined],
        ["cleanup"],
        ["abandon", item.en],
      ]);
      assert.ok(!actions.some(([kind, text]) => kind === "abandon" && text !== item.en));
    }
  }
});

test("normal 携带相同数字的退出码不显示私钥错误且不重试", () => {
  for (const item of PRIVATE_KEY_CASES) {
    for (const inFlight of [false, true]) {
      const actions = runClosed(
        {
          reason: "normal",
          code: item.code,
          message: `SECRET_NORMAL_${item.code}`,
          inFlight,
          attempt: inFlight ? 2 : 0,
        },
        zh,
      );
      assert.deepEqual(actions, [
        ["report", undefined],
        ["cleanup"],
        ["abandon", undefined],
      ]);
    }
  }
});

test("保留 2001 精确 RSA 停止提示与其他 2001 认证失败行为", () => {
  for (const inFlight of [false, true]) {
    assert.deepEqual(
      runClosed(
        {
          code: 2001,
          message: "服务器不支持 RSA SHA-2 签名",
          inFlight,
          attempt: inFlight ? 2 : 0,
        },
        zh,
      ),
      [
        ["report", zh("ssh.rsaSha2Unsupported")],
        ["cleanup"],
        ["abandon", zh("ssh.rsaSha2Unsupported")],
      ],
    );
    assert.deepEqual(
      runClosed(
        {
          code: 2001,
          message: "公钥认证被拒绝",
          inFlight,
          attempt: inFlight ? 2 : 0,
        },
        zh,
      ),
      [
        ["report", zh("pane.closedWith", "error", "公钥认证被拒绝")],
        ["cleanup"],
        ["abandon", zh("ssh.reconnect.authFailed")],
      ],
    );
  }
});

test("保留宿主 6002 私钥路径错误提示并停止重试", () => {
  assert.deepEqual(
    runClosed({ code: 6002, message: "private_key:target:empty" }, zh),
    [
      ["report", "目标主机的私钥路径为空。请在书签中填写私钥文件路径。"],
      ["cleanup"],
      ["abandon", "目标主机的私钥路径为空。请在书签中填写私钥文件路径。"],
    ],
  );
});

test("普通 1002 与 3002 保持原有重连调度", () => {
  for (const code of [1002, 3002]) {
    assert.deepEqual(
      runClosed({ code, message: "临时故障", inFlight: false, attempt: 0 }, zh),
      [
        ["report", zh("pane.closedWith", "error", "临时故障")],
        ["cleanup"],
        ["schedule", 1],
      ],
    );
    assert.deepEqual(
      runClosed({ code, message: "临时故障", inFlight: true, attempt: 2 }, zh),
      [
        ["report", zh("pane.closedWith", "error", "临时故障")],
        ["cleanup"],
        ["schedule", 3],
      ],
    );
  }
  // 关闭自动重连时普通 1002 仍按原逻辑提示原始错误并放弃。
  assert.deepEqual(
    runClosed({ code: 1002, message: "本地配置错误", autoReconnect: false }, zh),
    [
      ["report", zh("pane.closedWith", "error", "本地配置错误")],
      ["cleanup"],
      ["abandon", "本地配置错误"],
    ],
  );
});

test("网络断开与传输错误保持原有重连行为", () => {
  for (const reason of ["error", "peer_closed", "buffer_overflow"]) {
    const code = reason === "buffer_overflow" ? 3004 : 3003;
    assert.deepEqual(
      runClosed({ reason, code, message: "", inFlight: false, attempt: 0 }, zh),
      [
        ["report", zh("pane.closed", reason)],
        ["cleanup"],
        ["schedule", 1],
      ],
    );
    assert.deepEqual(
      runClosed({ reason, code, message: "", inFlight: true, attempt: 1 }, zh),
      [
        ["report", zh("pane.closed", reason)],
        ["cleanup"],
        ["schedule", 2],
      ],
    );
  }
});

test("重连中普通网络错误在关闭自动重连时改为通用重连失败提示", () => {
  assert.deepEqual(
    runClosed(
      {
        reason: "peer_closed",
        code: 3003,
        message: "",
        inFlight: true,
        attempt: 2,
        autoReconnect: false,
      },
      zh,
    ),
    [
      ["report", zh("pane.closed", "peer_closed")],
      ["cleanup"],
      ["abandon", zh("ssh.reconnect.failed")],
    ],
  );
});

test("非 error 关闭事件携带 2002 不按私钥格式错误提示", () => {
  assert.deepEqual(
    runClosed(
      {
        reason: "peer_closed",
        code: 2002,
        message: "SECRET_NETWORK_DETAIL",
        inFlight: false,
      },
      zh,
    ),
    [
      ["report", zh("pane.closedWith", "peer_closed", "SECRET_NETWORK_DETAIL")],
      ["cleanup"],
      ["abandon", zh("ssh.reconnect.authFailed")],
    ],
  );
});
