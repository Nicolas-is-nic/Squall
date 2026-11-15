import ReactDOM from "react-dom/client";
import App from "./App";
import { makeT, resolveLanguage } from "./L10n";
import "./styles.css";

/// 窗口标题先按系统语言占位；App 加载设置后再随界面语言更新
document.title = makeT(resolveLanguage("system"))("app.title");

ReactDOM.createRoot(document.getElementById("root") as HTMLElement).render(<App />);
