import SwiftUI

// MARK: - Home 快速连接页（5.4 page-home）

/// 无会话时的内容页：ink0 底，标题区 + qc-panel（工具条 + 快速连接行 + 主机列表/空态）。
/// 快速连接输入行为 Squall 融合项（参考实现无此元素，视觉从属面板）。
struct HomeView: View {
    @Environment(\.palette) private var p
    @ObservedObject var bookmarks: BookmarkStore
    let onConnectBookmark: (Bookmark) -> Void
    let onOpenManager: () -> Void
    let onNewHost: () -> Void
    let onLocalSession: () -> Void

    /// 列表模式：false=最近（RECENT），true=全部（ALL HOSTS）
    @State private var showAll = true
    @State private var filterText = ""

    /// RECENT = 最近连接成功前 5（1.3.0 真实化：lastConnectedAt 倒序，nil 排后）
    private var items: [Bookmark] {
        let base = showAll ? bookmarks.bookmarks : BookmarkStore.recentSorted(bookmarks.bookmarks)
        // 搜索过滤（D4）：名称/地址/用户名不区分大小写 contains
        let q = filterText.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return base }
        return base.filter {
            $0.title.lowercased().contains(q)
                || $0.host.lowercased().contains(q)
                || $0.username.lowercased().contains(q)
        }
    }
    var body: some View {
        GeometryReader { geo in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    homeHead
                    qcPanel
                }
                .padding(.horizontal, clampPadding(available: geo.size.width))
                .padding(.bottom, 40)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(p.ink0)
        // 书签总数变为零：清除首页搜索条件并恢复全部模式（重新有数据时按原规则显示列表）
        .onChange(of: bookmarks.bookmarks.count) { count in
            if count == 0 {
                filterText = ""
                showAll = true
            }
        }
    }

    /// 左右 padding：clamp(24px, 6vw, 90px)（5.4）
    private func clampPadding(available width: CGFloat) -> CGFloat {
        min(max(24, width * 0.06), 90)
    }

    // MARK: 标题区 home-head

    private var homeHead: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L10n.t("home.title"))
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(p.snow)
            Text(L10n.t("home.subtitle"))
                .font(.system(size: 12))
                .foregroundStyle(p.fog)
        }
        .padding(.top, 40)
    }

    // MARK: 面板 qc-panel：ink1 边框 line 圆角 8 margin-top 18

    private var qcPanel: some View {
        VStack(spacing: 0) {
            // 零书签：收起筛选与重复入口，只保留一组「新建主机」「本地终端」
            if bookmarks.bookmarks.isEmpty {
                emptyState
            } else {
                toolbar
                searchRow
                if items.isEmpty {
                    noMatchState
                } else {
                    hostList
                }
            }
        }
        .background(
            RoundedRectangle(cornerRadius: Radii.panel)
                .fill(p.ink1)
        )
        .overlay(
            RoundedRectangle(cornerRadius: Radii.panel)
                .stroke(p.line, lineWidth: 1)
        )
        .padding(.top, 18)
    }

    // MARK: 工具条 qc-toolbar：高 36（padding 9 14）下边框 line

    private var toolbar: some View {
        HStack(spacing: 10) {
            // cap 标注：IBM Plex Mono 11 fog 字距 2
            Text(showAll ? "ALL HOSTS" : "RECENT")
                .font(FontAssets.plexMono(11))
                .kerning(2)
                .foregroundStyle(p.fog)
            // 计数：IBM Plex Mono amber
            Text("\(items.count)")
                .font(FontAssets.plexMono(11))
                .foregroundStyle(p.amber)
            Spacer()
            // hint 按钮：最近 / 全部 切换
            SquallHintButton(title: showAll ? "RECENT" : "ALL HOSTS") {
                showAll.toggle()
            }
            // hint 按钮：本地终端（M1 清单功能入口）
            SquallHintButton(title: L10n.t("home.local")) {
                onLocalSession()
            }
            // hint 按钮：新建主机（打开管理器新建）
            SquallHintButton(title: L10n.t("home.newHost")) {
                onNewHost()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .overlay(alignment: .bottom) {
            Rectangle().fill(p.line).frame(height: 1)
        }
    }


    // MARK: 主机搜索过滤行（原快速连接行 1.3.0 改造；样式同管理器搜索框 5.5 mg-search）

    private var searchRow: some View {
        HStack(spacing: 8) {
            Text("›")
                .font(FontAssets.plexMono(12))
                .foregroundStyle(p.fog)
            ZStack(alignment: .leading) {
                if filterText.isEmpty {
                    Text(L10n.t("home.search.ph"))
                        .font(.system(size: 12))
                        .foregroundStyle(p.fog)
                        .lineLimit(1)
                        .allowsHitTesting(false)
                }
                TextField("", text: $filterText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .foregroundStyle(p.snow)
            }
            if !filterText.isEmpty {
                PaneIconButton(title: "×", disabled: false) { filterText = "" }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background(
            Capsule().fill(p.ink0)
        )
        .overlay(
            Capsule().stroke(p.line, lineWidth: 1)
        )
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .accessibilityLabel(Text(L10n.t("home.search.ph")))
    }

    // MARK: 主机列表 qc-row

    private var hostList: some View {
        VStack(spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, bookmark in
                QcRowView(bookmark: bookmark, index: index) {
                    onConnectBookmark(bookmark)
                }
                if index < items.count - 1 {
                    Rectangle()
                        .fill(p.rowSeparator)
                        .frame(height: 1)
                        .padding(.horizontal, 14)
                }
            }
        }
        .padding(.vertical, 2)
    }

    // MARK: 过滤空匹配态（区别于无书签空态，仅一行文案）

    private var noMatchState: some View {
        Text(L10n.t("home.noMatch"))
            .font(.system(size: 12))
            .foregroundStyle(p.fog)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24)
    }

    // MARK: 空态 qc-empty：纵向 padding 70/60 居中

    private var emptyState: some View {
        VStack(spacing: 12) {
            Text(L10n.t("home.empty.title"))
                .font(.system(size: 15))
                .foregroundStyle(p.snow)
            Text(L10n.t("home.empty.subtitle"))
                .font(.system(size: 12))
                .foregroundStyle(p.fog)
            HStack(spacing: 10) {
                SquallPrimaryButton(title: L10n.t("home.newHost")) {
                    onNewHost()
                }
                SquallButton(title: L10n.t("home.local")) {
                    onLocalSession()
                }
            }
            .padding(.top, 6)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 70)
        .padding(.horizontal, 60)
    }
}

// MARK: - 主机行（5.4 qc-row）：padding 14/9，内部间距 14，hover 底 ink2（0.12s）

struct QcRowView: View {
    @Environment(\.palette) private var p
    let bookmark: Bookmark
    let index: Int
    let onTap: () -> Void

    @State private var hover = false
    /// 入场动画（row-in）：0.2s 左移 6px 淡入
    @State private var appeared = false

    var body: some View {
        HStack(spacing: 14) {
            // 状态点：7px，默认 dot（在线 signal+光晕，数据接入后启用）
            Circle()
                .fill(p.dot)
                .frame(width: 7, height: 7)
            // 名称与地址共享可用空间（宽窗口不留固定列空白，窄窗口各自截断）
            Text(bookmark.title)
                .font(.system(size: 13))
                .foregroundStyle(p.snow)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .layoutPriority(1)
            Text(displayAddress)
                .font(.system(size: 12))
                .foregroundStyle(p.fog)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .layoutPriority(1)
            // 用户：右对齐 fog 12，最多占一列，超长稍作截断
            Text(bookmark.username)
                .font(.system(size: 12))
                .foregroundStyle(p.fog)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 110, alignment: .trailing)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(hover ? p.ink2 : Color.clear)
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .onTapGesture(perform: onTap)
        .animation(p.hoverAnimation, value: hover)
        // row-in 入场：0.2s 左移 6px 淡入，行间 18ms 递增封顶 72ms（7 章）
        .offset(x: appeared ? 0 : 6)
        .opacity(appeared ? 1 : 0)
        .onAppear {
            guard !appeared else { return }
            withAnimation(.easeOut(duration: 0.2).delay(staggerDelay)) {
                appeared = true
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text("\(bookmark.title) \(displayAddress)"))
        .accessibilityAddTraits(.isButton)
    }

    private var displayAddress: String {
        let port = bookmark.port.map { ":\($0)" } ?? ""
        return "\(bookmark.host)\(port)"
    }

    /// 18ms 递增，第 5 行（index 4）起统一 72ms
    private var staggerDelay: Double {
        min(Double(index) * 0.018, 0.072)
    }
}

// MARK: - hint 按钮（5.4）：无边框 12px fog 圆角 4 padding 2 8；hover 文字 snow 底 ink2

struct SquallHintButton: View {
    @Environment(\.palette) private var p
    let title: String
    var action: () -> Void

    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12))
                .foregroundStyle(hover ? p.snow : p.fog)
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: Radii.small)
                        .fill(hover ? p.ink2 : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .animation(p.hoverAnimation, value: hover)
        .accessibilityLabel(Text(title))
    }
}
