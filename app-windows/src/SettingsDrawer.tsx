import { open } from "@tauri-apps/plugin-dialog";
import { useT } from "./L10n";
import type { AppSettings } from "./types";

type Props = {
  settings: AppSettings;
  onChange: (next: AppSettings) => void;
  onClose: () => void;
};

/// 数值字段：− / 数值 / + / 单位（对齐 macOS NumberFieldRow）
function NumberField({
  value,
  min,
  max,
  step = 1,
  suffix,
  onChange,
}: {
  value: number;
  min: number;
  max: number;
  step?: number;
  suffix?: string;
  onChange: (value: number) => void;
}) {
  const apply = (next: number) => onChange(Math.min(max, Math.max(min, next)));
  return (
    <div className="settings-number">
      <button type="button" onClick={() => apply(value - step)}>
        −
      </button>
      <span>{value}</span>
      <button type="button" onClick={() => apply(value + step)}>
        +
      </button>
      {suffix && <em>{suffix}</em>}
    </div>
  );
}

function Toggle({ checked, onChange }: { checked: boolean; onChange: (value: boolean) => void }) {
  return (
    <input
      className="toggle"
      type="checkbox"
      checked={checked}
      onChange={(event) => onChange(event.target.checked)}
    />
  );
}

/// 设置抽屉：五组折叠字段，改完即时生效（对齐 macOS SettingsDrawer）
export default function SettingsDrawer({ settings, onChange, onClose }: Props) {
  const t = useT();
  const set = <K extends keyof AppSettings>(key: K, value: AppSettings[K]) =>
    onChange({ ...settings, [key]: value });

  return (
    <div className="drawer-backdrop">
      <div className="drawer">
        <div className="drawer-head">
          <h2>设置</h2>
          <button className="drawer-close" onClick={onClose} aria-label="关闭设置">
            ×
          </button>
        </div>

        <div className="settings-scroll">
          <section className="settings-section">
            <h3>终端</h3>
            <div className="settings-row">
              <span>字号</span>
              <NumberField
                value={settings.fontSize}
                min={12}
                max={24}
                onChange={(value) => set("fontSize", value)}
              />
            </div>
            <div className="settings-row">
              <span>回滚行数</span>
              <NumberField
                value={settings.scrollback}
                min={100}
                max={100000}
                step={100}
                onChange={(value) => set("scrollback", value)}
              />
            </div>
            <div className="settings-row">
              <span>光标风格</span>
              <select
                value={settings.cursorStyle}
                onChange={(event) => set("cursorStyle", event.target.value)}
              >
                <option value="block">方块</option>
                <option value="underline">下划线</option>
                <option value="bar">竖线</option>
              </select>
            </div>
            <div className="settings-row">
              <span>光标闪烁</span>
              <Toggle checked={settings.cursorBlink} onChange={(value) => set("cursorBlink", value)} />
            </div>
            <div className="settings-row">
              <span>终端类型</span>
              <input
                value={settings.terminalType}
                onChange={(event) => set("terminalType", event.target.value)}
              />
            </div>
          </section>

          <section className="settings-section">
            <h3>连接</h3>
            <div className="settings-row">
              <span>连接超时</span>
              <NumberField
                value={settings.sshReadyTimeout}
                min={1000}
                max={600000}
                step={1000}
                suffix="ms"
                onChange={(value) => set("sshReadyTimeout", value)}
              />
            </div>
            <div className="settings-row">
              <span>Keepalive 间隔</span>
              <NumberField
                value={settings.keepaliveInterval}
                min={0}
                max={600000}
                step={1000}
                suffix="ms"
                onChange={(value) => set("keepaliveInterval", value)}
              />
            </div>
            <div className="settings-row">
              <span>Keepalive 上限</span>
              <NumberField
                value={settings.keepaliveCount}
                min={1}
                max={60}
                onChange={(value) => set("keepaliveCount", value)}
              />
            </div>
          </section>

          <section className="settings-section">
            <h3>通用</h3>
            <div className="settings-row">
              <span>本地 Shell</span>
              <input
                value={settings.localShell}
                onChange={(event) => set("localShell", event.target.value)}
              />
            </div>
            <div className="settings-row settings-row-top">
              <span>界面语言</span>
              <div className="settings-stack">
                <select
                  value={settings.language}
                  onChange={(event) => set("language", event.target.value)}
                >
                  <option value="system">跟随系统</option>
                  <option value="zh">中文</option>
                  <option value="en">English</option>
                </select>
                <em className="settings-hint">切换语言需重启应用</em>
              </div>
            </div>
          </section>

          <section className="settings-section">
            <h3>SFTP 与传输</h3>
            <div className="settings-row">
              <span>初始显示隐藏文件</span>
              <Toggle
                checked={settings.sftpShowHidden}
                onChange={(value) => set("sftpShowHidden", value)}
              />
            </div>
            <div className="settings-row">
              <span>拖放传输冲突</span>
              <select
                value={settings.dragDrop}
                onChange={(event) => set("dragDrop", event.target.value)}
              >
                <option value="ask">询问</option>
                <option value="overwrite">覆盖</option>
                <option value="skip">跳过</option>
              </select>
            </div>
            <div className="settings-row settings-row-top">
              <span>外部编辑器</span>
              <div className="settings-stack">
                <input
                  value={settings.externalEditor}
                  onChange={(event) => set("externalEditor", event.target.value)}
                />
                <em className="settings-hint">{t("sftp.edit.pick.hint")}</em>
                <button
                  className="settings-pick-btn"
                  onClick={() => {
                    void open({
                      multiple: false,
                      directory: false,
                      filters: [{ name: t("sftp.edit.pick.exeFilter"), extensions: ["exe"] }],
                    })
                      .then((picked) => {
                        const path = Array.isArray(picked) ? picked[0] : picked;
                        if (path) set("externalEditor", path);
                      })
                      .catch(() => {});
                  }}
                >
                  {t("sftp.edit.pick.choose")}
                </button>
              </div>
            </div>
            <div className="settings-row">
              <span>本地面板起始目录</span>
              <input
                value={settings.startDirectoryLocal}
                onChange={(event) => set("startDirectoryLocal", event.target.value)}
              />
            </div>
            <div className="settings-row">
              <span>面板自动刷新</span>
              <Toggle
                checked={settings.sftpAutoRefresh}
                onChange={(value) => set("sftpAutoRefresh", value)}
              />
            </div>
            <div className="settings-row">
              <span>{t("settings.dblClickTransfer")}</span>
              <Toggle
                checked={settings.sftpDblClickTransfer}
                onChange={(value) => set("sftpDblClickTransfer", value)}
              />
            </div>
            <div className="settings-row">
              <span>显示大小列</span>
              <Toggle checked={settings.showSize} onChange={(value) => set("showSize", value)} />
            </div>
            <div className="settings-row">
              <span>显示时间列</span>
              <Toggle checked={settings.showMtime} onChange={(value) => set("showMtime", value)} />
            </div>
          </section>

          <section className="settings-section">
            <h3>连接与重连</h3>
            <div className="settings-row">
              <span>启用全局代理</span>
              <Toggle
                checked={settings.globalProxy}
                onChange={(value) => set("globalProxy", value)}
              />
            </div>
            <div className="settings-row">
              <span>默认代理</span>
              <input
                value={settings.defaultProxy}
                placeholder="socks5://127.0.0.1:1080"
                onChange={(event) => set("defaultProxy", event.target.value)}
              />
            </div>
            <div className="settings-row">
              <span>断线自动重连</span>
              <Toggle
                checked={settings.autoReconnect}
                onChange={(value) => set("autoReconnect", value)}
              />
            </div>
          </section>
        </div>
      </div>
    </div>
  );
}
