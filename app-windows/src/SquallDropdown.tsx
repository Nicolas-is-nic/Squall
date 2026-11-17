import { useState } from "react";

// MARK: - 自绘下拉（对齐 macOS SquallDropdown 的 overlayMode，React 载体实现）

export type DropdownOption = {
  /// 取值键（文件夹 id；根级为空串）
  value: string;
  /// 显示名（同名文件夹已由调用方消歧）
  label: string;
};

type Props = {
  value: string;
  options: DropdownOption[];
  onChange: (value: string) => void;
  ariaLabel?: string;
};

/// 浮层下拉：选项列表绝对定位覆盖在触发器下方，不参与布局流、不推挤下方控件。
/// 关闭方式与 macOS 一致（选中即关 / 再点触发器收起）；不实现点外部关闭与 Esc 分级。
export default function SquallDropdown({ value, options, onChange, ariaLabel }: Props) {
  const [open, setOpen] = useState(false);
  const current = options.find((option) => option.value === value) ?? options[0];

  return (
    <div className="qcmd-dropdown">
      <button
        type="button"
        className="qcmd-dropdown-trigger"
        aria-label={ariaLabel}
        aria-haspopup="listbox"
        aria-expanded={open}
        onClick={() => setOpen((prev) => !prev)}
      >
        <span className="qcmd-dropdown-value">{current?.label ?? ""}</span>
        <span className="qcmd-dropdown-caret">▾</span>
      </button>
      {open && (
        <div className="qcmd-dropdown-list" role="listbox">
          {options.map((option) => (
            <button
              key={option.value || "__root"}
              type="button"
              role="option"
              aria-selected={option.value === value}
              className={`qcmd-dropdown-item ${option.value === value ? "selected" : ""}`}
              onClick={() => {
                onChange(option.value);
                setOpen(false);
              }}
            >
              {option.label}
            </button>
          ))}
        </div>
      )}
    </div>
  );
}
