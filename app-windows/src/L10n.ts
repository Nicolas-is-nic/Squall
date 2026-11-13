import { createContext, useContext, useMemo } from "react";

/// 界面双语（对齐 macOS L10n）：中英字典 + 语言上下文
/// 文案 key 按「页面.用途」命名；新字符串必须两语齐备

type Dict = Record<string, [string, string]>;

const zh: Dict = {
  "app.brand": ["疾风终端", "Squall Terminal"],
  "tab.newSession": ["新建会话", "New session"],
  "tab.manager": ["连接管理器", "Manager"],
  "tab.sftp": ["SFTP", "SFTP"],
  "tab.tunnel": ["L/R/D 隧道", "L/R/D Tunnels"],
  "tab.split": ["分屏", "Split"],
  "tab.theme.light": ["黑夜", "Dark"],
  "tab.theme.dark": ["白天", "Light"],
  "ctx.copy": ["复制", "Copy"],
  "ctx.paste": ["粘贴", "Paste"],
  "ctx.clear": ["清屏", "Clear"],
  "ctx.zmodemSend": ["zmodem 发送", "Send via zmodem"],
  "ctx.trzszSend": ["trzsz 发送", "Send via trzsz"],
  "ctx.quickCmd": ["快速命令", "Quick commands"],
  "ctx.broadcast": ["广播输入", "Broadcast"],
  "ctx.cancelXfer": ["取消传输", "Cancel transfer"],
  "xfer.zmodem.start": ["zmodem 传输开始", "zmodem transfer started"],
  "xfer.zmodem.done": ["zmodem 传输完成", "zmodem transfer done"],
  "xfer.zmodem.failed": ["zmodem 传输失败", "zmodem transfer failed"],
  "xfer.trzsz.start": ["trzsz 传输开始", "trzsz transfer started"],
  "xfer.trzsz.done": ["trzsz 传输完成", "trzsz transfer done"],
  "xfer.trzsz.failed": ["trzsz 传输失败", "trzsz transfer failed"],
  "xfer.saved": ["已保存", "Saved"],
  "xfer.sendFailed": ["发送失败", "Send failed"],
  "transfer.history": ["传输历史", "History"],
  "transfer.empty": ["暂无记录", "No records"],
  "transfer.done": ["完成", "Done"],
  "transfer.list": ["传输列表", "Transfers"],
  "transfer.pause": ["暂停", "Pause"],
  "transfer.resume": ["续传", "Resume"],
  "transfer.cancel": ["取消", "Cancel"],
  "transfer.clear": ["清空", "Clear"],
  "transfer.count.running": ["{0} 进行中", "{0} running"],
  "transfer.count.queued": ["{0} 排队", "{0} queued"],
  "transfer.more": ["还有 {0} 项排队", "{0} more queued"],
  "transfer.cancelQueued": ["取消排队项", "Cancel queued"],
  "transfer.state.running": ["传输中", "Transferring"],
  "transfer.state.queued": ["排队中", "Queued"],
  "transfer.state.paused": ["已暂停", "Paused"],
  "transfer.state.failed": ["失败", "Failed"],
  "split.single": ["单窗格", "Single"],
  "split.twoColumns": ["左右分", "2 Columns"],
  "split.twoRows": ["上下分", "2 Rows"],
  "split.threeColumns": ["三列", "3 Columns"],
  "split.threeRows": ["三行", "3 Rows"],
  "split.twoTopOneBottom": ["上二下一", "2 Top 1 Bottom"],
  "split.oneTopTwoBottom": ["上一下二", "1 Top 2 Bottom"],
  "split.confirm.title": ["切换分屏布局", "Change Split Layout"],
  "split.confirm.message": [
    "切换为「{0}」会关闭超出的窗格，对应会话将结束。",
    "Switching to \"{0}\" closes the extra panes and ends their sessions.",
  ],
  "split.confirm.ok": ["关闭并切换", "Close & Switch"],
  "split.confirm.marked": ["将被关闭", "Will close"],
  "guide.title": ["此窗格未连接", "This pane is not connected"],
  "guide.local": ["本地终端", "Local terminal"],
  "guide.connect": ["连接主机", "Connect host"],
  "guide.closePane": ["关闭窗格", "Close pane"],
  "common.ok": ["确定", "OK"],
  "common.cancel": ["取消", "Cancel"],
  "common.close": ["关闭", "Close"],
  "common.delete": ["删除", "Delete"],
  "common.edit": ["编辑", "Edit"],
  "common.send": ["发送", "Send"],
  "common.rename": ["重命名", "Rename"],
  "common.closeTab": ["关闭标签", "Close tab"],
  "settings.title": ["设置", "Settings"],
  "settings.dblClickTransfer": ["双击传输文件", "Transfer file on double-click"],
  "sftp.mergeDirConflict": [
    "目标为同名目录，无法合并",
    "Target is a directory with the same name; merge is not possible",
  ],
};

const en: Dict = zh;

/// 语言上下文：值变化触发消费组件重渲染（t() 内部读当前语言）
export const LanguageContext = createContext<string>("zh");

export function resolveLanguage(setting: string): "zh" | "en" {
  if (setting === "en") return "en";
  if (setting === "zh") return "zh";
  // system：跟随系统语言
  return navigator.language.toLowerCase().startsWith("zh") ? "zh" : "en";
}

/// 翻译函数工厂（组件里经 useT() 获取，语言切换自动重渲染）
export function makeT(lang: string) {
  const index = lang === "en" ? 1 : 0;
  return (key: string, ...args: (string | number)[]) => {
    const pair = zh[key];
    let text = pair ? pair[index] : key;
    args.forEach((arg, i) => {
      text = text.replace(`{${i}}`, String(arg));
    });
    return text;
  };
}

export type Translate = ReturnType<typeof makeT>;

export function useT(): Translate {
  const lang = useContext(LanguageContext);
  return useMemo(() => makeT(lang), [lang]);
}
