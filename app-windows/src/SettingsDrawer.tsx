import { open } from "@tauri-apps/plugin-dialog";
import { useT } from "./L10n";
import { colorModes, terminalThemeIDs, type AppSettings } from "./types";

type Props = {
  settings: AppSettings;
  systemTheme: "light" | "dark";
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

/// 路径字段：失焦显示末段（视觉头部省略），聚焦编辑与保存保留完整原值
function PathField({ value, onChange }: { value: string; onChange: (value: string) => void }) {
  return (
    <div className="settings-path" title={value || undefined}>
      <input value={value} onChange={(event) => onChange(event.target.value)} />
      <span className="settings-path-view" aria-hidden="true">
        {value}
      </span>
    </div>
  );
}

/// 设置抽屉：五组折叠字段，改完即时生效（对齐 macOS SettingsDrawer）
export default function SettingsDrawer({ settings, systemTheme, onChange, onClose }: Props) {
  const t = useT();
  const set = <K extends keyof AppSettings>(key: K, value: AppSettings[K]) =>
    onChange({ ...settings, [key]: value });

  return (
    <div className="drawer-backdrop">
      <div className="drawer">
        <div className="drawer-head">
          <h2>{t("settings.title")}</h2>
          <button className="drawer-close" onClick={onClose} aria-label={t("settings.close")}>
            ×
          </button>
        </div>

        <div className="settings-scroll">
          <section className="settings-section">
            <h3>{t("settings.group.terminal")}</h3>
            <label className="settings-row">
              <span>{t("theme.mode")}</span>
              <select value={settings.theme} onChange={(event) => {
                const mode = colorModes[event.target.selectedIndex];
                if (mode) set("theme", mode);
              }}>
                {colorModes.map((mode) => (
                  <option key={mode} value={mode}>
                    {mode === "system" ? t("theme.current", t("theme." + systemTheme)) : t("theme." + mode)}
                  </option>
                ))}
              </select>
            </label>
            {(["lightTerminalTheme", "darkTerminalTheme"] as const).map((key) => (
              <label key={key} className="settings-row">
                <span>{t("theme." + key)}</span>
                <select value={settings[key]} onChange={(event) => {
                  const id = terminalThemeIDs[event.target.selectedIndex];
                  if (id) set(key, id);
                }}>
                  {terminalThemeIDs.map((id) => (
                    <option key={id} value={id}>{t("theme." + id)}</option>
                  ))}
                </select>
              </label>
            ))}
            <div className="settings-row">
              <span>{t("settings.fontSize")}</span>
              <NumberField
                value={settings.fontSize}
                min={12}
                max={24}
                onChange={(value) => set("fontSize", value)}
              />
            </div>
            <div className="settings-row">
              <span>{t("settings.scrollback")}</span>
              <NumberField
                value={settings.scrollback}
                min={100}
                max={100000}
                step={100}
                onChange={(value) => set("scrollback", value)}
              />
            </div>
            <div className="settings-row">
              <span>{t("settings.cursorStyle")}</span>
              <select
                value={settings.cursorStyle}
                onChange={(event) => set("cursorStyle", event.target.value)}
              >
                <option value="block">{t("settings.cursor.block")}</option>
                <option value="underline">{t("settings.cursor.underline")}</option>
                <option value="bar">{t("settings.cursor.bar")}</option>
              </select>
            </div>
            <div className="settings-row">
              <span>{t("settings.cursorBlink")}</span>
              <Toggle checked={settings.cursorBlink} onChange={(value) => set("cursorBlink", value)} />
            </div>
            <div className="settings-row">
              <span>{t("settings.terminalType")}</span>
              <input
                value={settings.terminalType}
                onChange={(event) => set("terminalType", event.target.value)}
              />
            </div>
          </section>

          <section className="settings-section">
            <h3>{t("settings.group.connection")}</h3>
            <div className="settings-row">
              <span>{t("settings.connectTimeout")}</span>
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
              <span>{t("settings.keepaliveInterval")}</span>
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
              <span>{t("settings.keepaliveCount")}</span>
              <NumberField
                value={settings.keepaliveCount}
                min={1}
                max={60}
                onChange={(value) => set("keepaliveCount", value)}
              />
            </div>
          </section>

          <section className="settings-section">
            <h3>{t("settings.group.general")}</h3>
            <div className="settings-row">
              <span>{t("settings.localShell")}</span>
              <PathField
                value={settings.localShell}
                onChange={(value) => set("localShell", value)}
              />
            </div>
            <div className="settings-row settings-row-top">
              <span>{t("settings.language")}</span>
              <div className="settings-stack">
                <select
                  value={settings.language}
                  onChange={(event) => set("language", event.target.value)}
                >
                  <option value="system">{t("settings.language.system")}</option>
                  <option value="zh">{t("settings.language.zh")}</option>
                  <option value="en">English</option>
                </select>
                <em className="settings-hint">{t("settings.languageHint")}</em>
              </div>
            </div>
          </section>

          <section className="settings-section">
            <h3>{t("settings.group.sftp")}</h3>
            <div className="settings-row">
              <span>{t("settings.showHidden")}</span>
              <Toggle
                checked={settings.sftpShowHidden}
                onChange={(value) => set("sftpShowHidden", value)}
              />
            </div>
            <div className="settings-row">
              <span>{t("settings.dragDrop")}</span>
              <select
                value={settings.dragDrop}
                onChange={(event) => set("dragDrop", event.target.value)}
              >
                <option value="ask">{t("settings.dragDrop.ask")}</option>
                <option value="overwrite">{t("settings.dragDrop.overwrite")}</option>
                <option value="skip">{t("settings.dragDrop.skip")}</option>
              </select>
            </div>
            <div className="settings-row settings-row-top">
              <span>{t("settings.externalEditor")}</span>
              <div className="settings-stack">
                <PathField
                  value={settings.externalEditor}
                  onChange={(value) => set("externalEditor", value)}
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
              <span>{t("settings.startDirLocal")}</span>
              <PathField
                value={settings.startDirectoryLocal}
                onChange={(value) => set("startDirectoryLocal", value)}
              />
            </div>
            <div className="settings-row">
              <span>{t("settings.autoRefresh")}</span>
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
              <span>{t("settings.showSizeCol")}</span>
              <Toggle checked={settings.showSize} onChange={(value) => set("showSize", value)} />
            </div>
            <div className="settings-row">
              <span>{t("settings.showMtimeCol")}</span>
              <Toggle checked={settings.showMtime} onChange={(value) => set("showMtime", value)} />
            </div>
          </section>

          <section className="settings-section">
            <h3>{t("settings.group.reconnect")}</h3>
            <div className="settings-row">
              <span>{t("settings.globalProxy")}</span>
              <Toggle
                checked={settings.globalProxy}
                onChange={(value) => set("globalProxy", value)}
              />
            </div>
            <div className="settings-row">
              <span>{t("settings.defaultProxy")}</span>
              <input
                value={settings.defaultProxy}
                placeholder="socks5://127.0.0.1:1080"
                onChange={(event) => set("defaultProxy", event.target.value)}
              />
            </div>
            <div className="settings-row">
              <span>{t("settings.autoReconnect")}</span>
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
