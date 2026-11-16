import { useT } from "./L10n";
import { SplitCloseMarks } from "./SplitChrome";
import type { SplitArea } from "./SplitChrome";
import type { SplitNode } from "./types";

type Props = {
  layout: SplitNode;
  /// 聚焦窗格下标（克隆目标）
  focusedPane: number;
  /// 卡片展示的连接目标（主机名；本地会话为标签标题）
  hostLabel: string;
  /// 分屏宿主实测矩形（侧栏挤压后自动缩窄，标记与窗格严格重合）
  area: SplitArea;
  onCancel: () => void;
  onConfirm: () => void;
};

/// 标签克隆确认层（1.3.0 条目三；多窗格标签克隆前确认聚焦窗格）
/// 范式与收缩确认同构：遮罩 / 窗格标记 / 卡片三层；
/// 标记夹在遮罩之上、卡片之下；克隆用 signal 绿且无斜线（红+斜线=删除警示，语义不混用）
export default function CloneConfirmLayer({
  layout,
  focusedPane,
  hostLabel,
  area,
  onCancel,
  onConfirm,
}: Props) {
  const t = useT();
  return (
    <div className="split-confirm-layer clone-confirm-layer">
      <div className="split-confirm-scrim" onClick={onCancel} />
      <SplitCloseMarks
        layout={layout}
        closing={[focusedPane]}
        area={area}
        markColor="var(--signal)"
        markLabel={t("clone.confirm.marked")}
        hatched={false}
      />
      <div className="modal split-confirm-card" role="dialog" aria-modal="true">
        <h2>{t("clone.confirm.title")}</h2>
        <p className="split-confirm-text">{t("clone.confirm.desc", hostLabel)}</p>
        <div className="modal-actions">
          <button onClick={onCancel}>{t("common.cancel")}</button>
          <button className="primary" onClick={onConfirm}>
            {t("clone.confirm.ok")}
          </button>
        </div>
      </div>
    </div>
  );
}
