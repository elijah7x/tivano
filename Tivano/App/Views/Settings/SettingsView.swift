import AppKit
import SwiftUI

enum SettingsPage: String, CaseIterable, Identifiable {
    case appearance
    case conversation
    case providers
    case models
    case hydra
    case connections
    case archive
    case tokenUsage
    case experimental
    case extensions
    case about
    case hushwood

    var id: String { rawValue }

    var title: String {
        switch self {
        case .appearance: "Appearance"
        case .conversation: "Conversation"
        case .providers: "Provider management"
        case .models: "Model selection"
        case .hydra: "Sub-agent Modes"
        case .connections: "Connections"
        case .archive: "Storage"
        case .tokenUsage: "Token usage"
        case .experimental: "Experimental"
        case .extensions: "Extensions"
        case .about: "About"
        case .hushwood: "hushwood"
        }
    }

    var symbol: String {
        switch self {
        case .appearance: "paintpalette"
        case .conversation: "bubble.left.and.bubble.right"
        case .providers: "cpu"
        case .models: "slider.horizontal.3"
        case .hydra: "point.3.connected.trianglepath.dotted"
        case .connections: "puzzlepiece.extension"
        case .archive: "internaldrive"
        case .tokenUsage: "chart.bar.xaxis"
        case .experimental: "flask"
        case .extensions: "square.grid.2x2"
        case .about: "info.circle"
        case .hushwood: "leaf"
        }
    }

    var tint: Color {
        switch self {
        case .appearance: Color(red: 0.85, green: 0.44, blue: 0.36)
        case .conversation: Chrome.gray
        case .providers: Chrome.blue
        case .models: Color(red: 0.686, green: 0.322, blue: 0.871)
        case .hydra: Color(red: 0.188, green: 0.690, blue: 0.780)
        case .connections: Color(red: 0.95, green: 0.55, blue: 0.20)
        case .archive: Chrome.orange
        case .tokenUsage: Color(red: 0.36, green: 0.55, blue: 0.95)
        case .experimental: Color(red: 0.49, green: 0.42, blue: 0.86)
        case .extensions: Color(red: 0.45, green: 0.47, blue: 0.88)
        case .about: Color(red: 0.204, green: 0.780, blue: 0.349)
        case .hushwood: Chrome.secondaryText
        }
    }

    var keywords: [String] {
        switch self {
        case .appearance: [
            "appearance", "language", "languages", "theme", "style", "liquid glass", "texture", "create", "creation", "serif", "solid", "transparency", "transparent", "opacity", "glass", "dark", "light", "system", "accent", "accent color", "tint", "avocado", "matcha", "emerald", "glacier", "sea blue", "sky blue", "lavender", "rose", "raspberry", "coral", "honey", "text", "size", "font", "zoom", "wallpaper", "softness", "weather", "weather window", "porthole", "full window",
            "外观", "语言", "主题", "液态玻璃", "质感", "创作", "衬线", "透明度", "强调色", "牛油果", "抹茶", "翡翠", "冰川", "海蓝", "天蓝", "薰衣草", "玫瑰", "树莓", "珊瑚", "蜂蜜", "壁纸", "柔化", "天气窗", "舷窗", "落地窗", "字号",
            "外觀", "語言", "主題", "液態玻璃", "質感", "創作", "襯線", "透明度", "強調色", "酪梨綠", "抹茶", "翡翠", "冰川藍", "海藍", "天藍", "薰衣草紫", "玫瑰", "覆盆子", "珊瑚紅", "蜂蜜金", "桌布", "柔化", "天氣窗", "字級",
            "外観", "言語", "テーマ", "Liquid Glass", "質感", "クリエイション", "セリフ", "透明度", "アクセントカラー", "アボカド", "抹茶", "エメラルド", "グレイシャー", "シーブルー", "スカイブルー", "ラベンダー", "ローズ", "ラズベリー", "コーラル", "ハニー", "壁紙", "やわらかさ", "天気ウィンドウ", "文字サイズ",
            "화면 스타일", "외관", "언어", "테마", "질감", "크리에이션", "세리프", "투명도", "강조 색상", "아보카도", "말차", "에메랄드", "글레이셔", "바다 파랑", "하늘 파랑", "라벤더", "로즈", "라즈베리", "코랄", "허니", "배경화면", "부드러움", "날씨 창", "글자 크기",
            "apparence", "langue", "langues", "thème", "style", "verre liquide", "texture", "création", "empattements", "transparence", "opacité", "sombre", "clair", "couleur d'accentuation", "vert avocat", "matcha", "émeraude", "glacier", "bleu mer", "bleu ciel", "lavande", "rose", "framboise", "corail", "miel", "fond d'écran", "douceur", "fenêtre météo", "taille du texte", "police",
        ]
        case .conversation: [
            "general", "conversation", "new thread", "location", "default model", "permissions", "workspace", "worktree", "downloads", "recent downloads", "finish", "finished", "sound", "chime", "predictions", "composer", "thread cues", "cue", "compact", "compact replies", "concise", "brief", "short", "auto-hide", "top controls", "sleep", "power", "awake", "lid", "clamshell", "titles", "thread titles", "delete", "confirm", "shelve", "auto-shelve", "quick chat", "global shortcut", "shortcut", "hotkey", "voice", "speech", "talk", "call", "microphone", "mic", "realtime", "orb", "codex", "style",
            "对话", "通用", "位置", "权限", "工作区", "最近下载", "提示音", "预测", "脉络", "会话脉络", "进度线索", "极简", "极简回复", "精简", "简洁", "休眠", "合盖", "标题", "删除", "搁置", "快速对话", "全局快捷键", "快捷键", "语音", "麦克风", "通话",
            "對話", "一般", "位置", "權限", "工作區", "最近下載", "提示音", "預測", "睡眠", "標題", "刪除", "封存", "暫存", "語音", "麥克風", "通話",
            "一般", "会話", "場所", "権限", "ワークスペース", "最近のダウンロード", "チャイム", "予測", "スリープ", "タイトル", "削除", "一時退避", "音声", "マイク", "通話",
            "대화", "일반", "위치", "권한", "작업 공간", "최근 다운로드", "알림음", "예측", "잠자기", "제목", "삭제", "보관", "보류", "음성", "마이크", "통화",
            "général", "conversation", "emplacement", "autorisations", "permissions", "espace de travail", "téléchargements récents", "son", "prédictions", "veille", "titres", "supprimer", "mettre de côté", "voix", "micro", "microphone", "appel",
        ]
        case .providers: [
            "providers", "provider", "setup", "management", "tivano code", "byok", "endpoint", "endpoints", "anthropic", "openai", "openrouter", "ollama", "custom", "kimi", "pi", "codex", "claude", "claude code", "cursor", "opencode", "opencode zen", "opencode go", "zen", "grok", "grok build", "deepseek", "deepseek harness", "dsh", "meta", "muse", "spark", "zai", "z.ai", "zcode", "glm", "coding plan", "devin", "cognition", "antigravity", "agy", "google", "gemini", "copilot", "github", "command code", "commandcode", "cmd", "minimax", "mcode", "sign in", "login", "api key", "usage", "limits", "limit", "plan", "quota", "credits", "balance",
            "服务商", "管理", "端点", "自定义",
            "供應商", "提供者", "管理", "登入", "金鑰", "用量", "額度", "配額", "餘額",
            "プロバイダー", "管理", "サインイン", "ログイン", "api キー", "使用量", "上限", "クォータ", "残高",
            "제공자", "공급자", "관리", "로그인", "api 키", "사용량", "한도", "할당량", "잔액",
            "fournisseur", "fournisseurs", "gestion", "connexion", "clé api", "utilisation", "limites", "quota", "crédits", "solde",
        ]
        case .models: [
            "model", "models", "effort", "reasoning", "fast", "slider", "picker", "group", "outdated", "text generation", "background model", "commit", "commit message", "instructions", "cue", "cues", "thread cue", "thread cues",
            "模型", "后台模型", "文本生成", "提交", "脉络", "会话脉络", "进度线索",
            "模型", "背景模型", "文字生成", "提交", "群組", "推理強度", "脈絡", "對話脈絡",
            "モデル", "バックグラウンドモデル", "テキスト生成", "コミット", "グループ", "推論レベル", "文脈", "スレッドの文脈",
            "모델", "백그라운드 모델", "텍스트 생성", "커밋", "그룹", "추론 강도", "맥락", "스레드 맥락",
            "modèle", "modèles", "modèle en arrière-plan", "génération de texte", "commit", "groupe", "effort", "raisonnement", "rapide", "repère", "repères", "repères de conversation",
        ]
        case .hydra: [
            "hydra", "chimera", "heads", "lead", "lead model", "lead model & sub-agents", "sub-agent modes", "subagents", "sub-agents", "subagent", "agents", "team", "orchestrator", "worker", "casting", "presets", "roles", "parallel", "delegate", "delegation", "review", "queue", "combo", "combos", "pair", "pairs", "same-model", "preset", "adaptive", "strengths", "suggested",
            "主模型", "主模型和子代理", "子代理模式", "组合", "同模型", "预设子代理", "自适应", "启发式", "模型特长", "推荐组合", "主代理", "子代理", "子智能体", "选角", "预设", "角色", "委派", "审查",
            "主模型", "主模型與子代理", "組合", "同模型", "預設子代理", "自適應", "模型專長", "推薦組合", "主代理", "子代理", "指派", "預設", "角色", "委派", "審查", "佇列",
            "リードモデル", "コンボ", "同一モデル", "プリセット", "アダプティブ", "得意分野", "おすすめコンボ", "リード", "サブエージェント", "チーム", "割り当て", "役割", "委譲", "レビュー", "キュー",
            "리드 모델", "콤보", "동일 모델", "프리셋", "적응형", "모델 강점", "추천 콤보", "리드", "하위 에이전트", "서브에이전트", "팀", "배정", "역할", "위임", "검토", "대기열",
            "modèle principal", "combinaisons", "combos", "même modèle", "préréglage", "adaptatif", "points forts", "équipe", "agent principal", "sous-agent", "sous-agents", "déléguer", "rôles", "revue", "file",
        ]
        case .connections: [
            "connections", "mcp", "model context protocol", "servers", "tools", "connect", "integrations", "local control", "control", "cli", "remote mcp", "remote", "code hosts", "git", "pull request", "github", "gitlab", "gitea", "cursor origin", "origin", "repository", "repositories", "repo", "account", "playwright", "notion", "linear", "slack", "figma", "supabase", "stripe", "resend", "email", "context7", "sentry", "postgres", "browser", "netlify", "deploy", "hosting",
            "连接", "本地控制", "远程", "代码托管",
            "連線", "本機控制", "遠端", "程式碼託管", "伺服器", "儲存庫", "拉取請求",
            "接続", "ローカル制御", "リモート", "コードホスト", "サーバー", "リポジトリ",
            "연결", "로컬 제어", "원격", "코드 호스트", "서버", "저장소",
            "connexions", "contrôle local", "distant", "hébergeurs de code", "serveur", "serveurs", "dépôt",
        ]
        case .archive: [
            "storage", "space", "disk", "worktree", "worktrees", "reveal", "finder", "build", "cache", "clean", "archive", "archived", "restore",
            "存储", "空间", "工作树", "归档", "清理", "缓存",
            "儲存空間", "空間", "磁碟", "工作樹", "封存", "清理", "快取", "還原",
            "ストレージ", "容量", "ディスク", "キャッシュ", "削除", "アーカイブ", "復元",
            "저장 공간", "디스크", "캐시", "정리", "보관", "복원",
            "stockage", "espace", "disque", "cache", "nettoyer", "archiver", "archive", "restaurer",
        ]
        case .tokenUsage: [
            "token", "tokens", "usage", "cost", "spend", "token taken", "tokentaken", "statistics", "data source",
            "词元", "词元用量", "Token 用量", "用量", "统计", "费用", "花费",
            "詞元", "詞元用量", "Token 用量", "用量", "統計", "費用",
            "使用量", "統計", "コスト", "費用",
            "사용량", "통계", "비용",
            "utilisation", "statistiques", "jeton", "jetons", "coût",
        ]
        case .experimental: [
            "experimental", "labs", "early", "decision", "decision model", "gemini decision", "jev",
            "实验", "实验性", "实验性功能", "决策", "决策模型",
            "實驗", "實驗性", "實驗性功能", "決策", "決策模型",
            "実験", "実験的機能", "意思決定モデル",
            "실험", "실험적 기능", "결정 모델",
            "expérimental", "modèle de décision",
        ]
        case .extensions: [
            "extensions", "extension", "optional", "optional features", "features", "sidebar", "connections", "mcp", "token usage", "tokens", "experimental",
            "延展", "扩展", "可选功能", "连接", "词元用量", "实验", "实验性功能",
            "延展", "擴充", "可選功能", "連線", "詞元用量", "實驗", "實驗性功能",
            "拡張", "拡張機能", "オプション機能", "接続", "トークン使用量", "実験",
            "확장", "확장 기능", "선택 기능", "연결", "토큰 사용량", "실험",
            "extensions", "extension", "fonctionnalités optionnelles", "connexions", "utilisation des jetons", "expérimental",
        ]
        case .about: [
            "about", "version", "update", "updates", "software update", "auto-update", "release", "changelog", "channel", "stability", "stable", "preview", "beta",
            "credits", "acknowledgements", "thanks", "license", "licenses", "third-party", "droppy", "zeron", "swiftterm", "orbs", "trademark", "keepsake", "keepsakes", "early supporter",
            "版本", "关于", "更新", "通道", "稳定性", "稳定版", "预览版", "测试版", "致谢", "许可", "许可证", "开源", "信物", "纪念物",
            "版本", "關於", "更新", "通道", "穩定版", "預覽版", "測試版", "致謝", "授權條款", "許可證", "開源", "信物", "紀念物", "早期支持者",
            "バージョン", "情報", "アップデート", "更新", "チャネル", "安定版", "プレビュー", "ベータ", "クレジット", "謝辞", "ライセンス", "オープンソース", "記念品", "初期サポーター",
            "버전", "정보", "업데이트", "채널", "안정", "프리뷰", "베타", "크레딧", "감사의 글", "라이선스", "오픈 소스", "기념품", "초기 후원자",
            "version", "à propos", "mise à jour", "mises à jour", "canal", "stable", "aperçu", "bêta", "crédits", "remerciements", "licence", "licences", "souvenir", "souvenirs", "premiers soutiens",
        ]
        case .hushwood: [
            "hushwood", "studio", "open-source", "tools", "tivano", "beread", "haustyle", "token taken", "jing", "markode", "turna",
            "工作室", "开源作品",
        ]
        }
    }

    static var menuPages: [SettingsPage] {
        allCases.filter { $0 != .hushwood }
    }

    static func filtered(matching rawQuery: String) -> [SettingsPage] {
        let query = rawQuery.trimmed
        guard !query.isEmpty else { return menuPages }
        return menuPages.filter { page in
            ([page.title] + page.keywords).contains { key in
                [key, Chrome.localized(key)].contains {
                    $0.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
                }
            }
        }
    }
}

@MainActor
@Observable
final class SettingsNavigation {
    static let shared = SettingsNavigation()
    private(set) var isPresented = false
    var page: SettingsPage = .appearance
    private(set) var archiveSearchRevision: UInt64 = 0
    @ObservationIgnored private var pendingArchiveSearchQuery: String?
    @ObservationIgnored private var pendingOpenAllArchivedRevision: UInt64 = 0

    private static var transitionAnimation: Animation? {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            ? nil
            : .easeOut(duration: 0.14)
    }

    func present(page: SettingsPage? = nil) {
        withAnimation(Self.transitionAnimation) {
            if let page { self.page = page }
            isPresented = true
        }
    }

    func dismiss() {
        clearPendingArchiveSearch()
        guard isPresented else { return }
        withAnimation(Self.transitionAnimation) { isPresented = false }
    }

    func openArchivedChatsSearch(query: String) {
        pendingArchiveSearchQuery = query
        archiveSearchRevision &+= 1
        if archiveSearchRevision == 0 { archiveSearchRevision = 1 }
        pendingOpenAllArchivedRevision = archiveSearchRevision
        WindowManager.shared.showSettings(page: .archive)
    }

    func consumePendingArchiveSearchQuery() -> String? {
        defer { pendingArchiveSearchQuery = nil }
        return pendingArchiveSearchQuery
    }

    func consumePendingOpenAllArchived() -> Bool {
        guard pendingOpenAllArchivedRevision != 0,
              pendingOpenAllArchivedRevision == archiveSearchRevision else {
            return false
        }
        pendingOpenAllArchivedRevision = 0
        return true
    }

    func clearPendingArchiveSearch() {
        pendingArchiveSearchQuery = nil
        pendingOpenAllArchivedRevision = 0
    }
}

struct SettingsSidebar: View {
    @Environment(AppModel.self) private var model
    @Bindable private var navigation = SettingsNavigation.shared
    @State private var scrollTracker = SettingsScrollTracker()

    private var page: SettingsPage { navigation.page }

    private var visiblePages: [SettingsPage] {
        let settings = model.settings
        return SettingsPage.menuPages.filter { page in
            switch page {
            case .connections: settings.extensionsConnectionsEnabled
            case .tokenUsage: settings.extensionsTokenUsageEnabled
            case .experimental: settings.extensionsExperimentalEnabled
            default: true
            }
        }
    }

    var body: some View {
        let visiblePages = self.visiblePages
        VStack(alignment: .leading, spacing: 0) {
            Color.clear
                .frame(height: Chrome.trafficLightDiameter)
                .padding(.top, Chrome.trafficLightTop)
            SettingsBackRow {
                WindowManager.shared.hideSettings()
            }
            .padding(.horizontal, Chrome.listInset)
            .padding(.top, 16)
            ScrollView {
                SettingsPageList(
                    pages: visiblePages,
                    selected: page,
                    hasUnseenKeepsakes: model.hasUnseenKeepsakes,
                    isFrozen: scrollTracker.isFrozen
                ) { navigation.page = $0 }
            }
            .padding(.top, 4)
            .onScrollGeometryChange(for: CGFloat.self, of: { $0.contentOffset.y }) { _, _ in
                scrollTracker.note()
            }
            .onScrollPhaseChange { _, phase in
                if phase == .interacting { scrollTracker.note() } else { scrollTracker.coast() }
            }
            .scrollIndicators(.never)

            SettingsHushwoodFooterButton(
                isSelected: page == .hushwood
            ) {
                navigation.page = .hushwood
            }
            .padding(.horizontal, Chrome.listInset)
            .padding(.top, 6)
            .padding(.bottom, 12)
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .background { WindowDragArea() }
        .onAppear {
            let pages = self.visiblePages
            if navigation.page != .hushwood, !pages.contains(navigation.page), let first = pages.first {
                navigation.page = first
            }
        }
        .onDisappear { scrollTracker.end() }
        .onChange(of: visiblePages) { _, pages in
            guard page != .hushwood, !pages.isEmpty, !pages.contains(page), let first = pages.first else { return }
            navigation.page = first
        }
    }
}

private struct SettingsHushwoodFooterButton: View {
    let isSelected: Bool
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Chrome.rowCornerRadius, style: .continuous)
        Button(action: action) {
            HStack(spacing: 7) {
                Image("HushwoodBrandSeal")
                    .renderingMode(.template)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(width: 17, height: 17)
                Image("HushwoodWordmark")
                    .renderingMode(.template)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(height: 12.5)
            }
            .foregroundStyle(Chrome.primaryText.opacity(isSelected ? 0.96 : (isHovering ? 0.88 : 0.56)))
            .padding(.horizontal, Chrome.rowHorizontalPadding)
            .frame(height: Chrome.rowHeight + 2)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .background {
            shape
                .fill(isSelected ? Chrome.overlay(0.10) : (isHovering ? Chrome.overlay(0.045) : .clear))
                .animation(Chrome.hover, value: isHovering)
                .animation(Chrome.hover, value: isSelected)
        }
        .animation(Chrome.hover, value: isHovering)
        .animation(Chrome.hover, value: isSelected)
        .onHover { hovering in
            guard isHovering != hovering else { return }
            isHovering = hovering
        }
        .padding(.leading, SettingsSidebarMetrics.textLeading - Chrome.rowHorizontalPadding)
        .accessibilityLabel(Text(verbatim: "hushwood"))
        .accessibilityAddTraits(isSelected ? [.isSelected, .isButton] : .isButton)
    }
}

private struct SettingsBackRow: View {
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Chrome.rowCornerRadius, style: .continuous)
        let scale = TypeScale.shared.ui(13) / 14
        let markWidth = 7.8 * scale
        let markLeading = min(7.5, 15.3 - markWidth)
        Button(action: action) {
            HStack(spacing: 0) {
                ZStack(alignment: .leading) {
                    Color.clear
                    SettingsBackMark(
                        tipRadius: 0.78 * scale,
                        wingRadius: 0.85 * scale,
                        notchDepth: 0.38,
                        frontCurve: 0.04
                    )
                    .frame(width: markWidth, height: 9.0 * scale)
                    .padding(.leading, markLeading)
                    .offset(x: isHovering ? -1.5 : 0)
                    .animation(Chrome.hover, value: isHovering)
                }
                .frame(width: SettingsSidebarMetrics.textLeading, height: Chrome.rowHeight + 2)
                Text("Home")
                    .font(.ui(.body, weight: .medium))
                    .lineLimit(1)
                Spacer(minLength: 4)
            }
            .foregroundStyle(isHovering ? Chrome.primaryText : Chrome.secondaryText)
            .padding(.trailing, Chrome.rowHorizontalPadding)
            .frame(height: Chrome.rowHeight + 2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .background {
            shape
                .fill(isHovering ? Chrome.overlay(0.06) : .clear)
                .animation(Chrome.hover, value: isHovering)
        }
        .onHover { hovering in
            guard isHovering != hovering else { return }
            isHovering = hovering
        }
        .help(Text(verbatim: Chrome.localized("Back to your threads")))
        .accessibilityLabel(Text("Back to your threads"))
    }
}

/// Sculpted swallowtail wedge for the Settings tray back header: warm rounded tips, no horizontal
/// shaft, and a carved rear arc whose visual density matches medium-weight CJK/Latin type.
private struct SettingsBackMark: Shape {
    var tipRadius: CGFloat
    var wingRadius: CGFloat
    var notchDepth: CGFloat
    var frontCurve: CGFloat

    func path(in rect: CGRect) -> Path {
        let w = rect.width
        let h = rect.height
        let nose = CGPoint(x: rect.minX, y: rect.midY)
        let top = CGPoint(x: rect.maxX, y: rect.minY)
        let bottom = CGPoint(x: rect.maxX, y: rect.maxY)
        let notch = CGPoint(x: rect.maxX - w * notchDepth, y: rect.midY)

        func step(_ from: CGPoint, _ toward: CGPoint, _ dist: CGFloat) -> CGPoint {
            let dx = toward.x - from.x, dy = toward.y - from.y
            let len = hypot(dx, dy)
            guard len > 0 else { return from }
            let d = min(dist, len * 0.45)
            return CGPoint(x: from.x + dx / len * d, y: from.y + dy / len * d)
        }
        func mid(_ a: CGPoint, _ b: CGPoint) -> CGPoint {
            CGPoint(x: (a.x + b.x) * 0.5, y: (a.y + b.y) * 0.5)
        }

        let n1 = step(nose, top, tipRadius * 1.45)
        let n2 = step(nose, bottom, tipRadius * 1.45)
        let t1 = step(top, nose, wingRadius * 1.3)
        let t2 = step(top, notch, wingRadius * 1.25)
        let b1 = step(bottom, notch, wingRadius * 1.25)
        let b2 = step(bottom, nose, wingRadius * 1.3)
        let k1 = step(notch, top, wingRadius * 1.4)
        let k2 = step(notch, bottom, wingRadius * 1.4)

        let topMid = mid(n1, t1)
        let topCtrl = CGPoint(x: topMid.x - h * frontCurve * 0.4, y: topMid.y - h * frontCurve)

        var path = Path()
        path.move(to: n1)
        path.addQuadCurve(to: t1, control: topCtrl)
        path.addQuadCurve(to: t2, control: top)
        path.addLine(to: k1)
        path.addQuadCurve(to: k2, control: notch)
        path.addLine(to: b1)
        path.addQuadCurve(to: b2, control: bottom)
        path.addLine(to: n2)
        path.addQuadCurve(to: n1, control: nose)
        path.closeSubpath()
        return path
    }
}

private enum SettingsSidebarMetrics {
    static let rowSpacing: CGFloat = 1
    static let textLeading: CGFloat = 20
    static let tickHeight: CGFloat = 2
    static let minorTickHeight: CGFloat = 1.5
    static var pitch: CGFloat { Chrome.rowHeight + rowSpacing }
}

/// Icon-less settings page list with a leading tick scale and neighbour magnification on hover,
/// following `TimelineMinimapRail`'s pitch-mapped continuous hover geometry.
private struct SettingsPageList: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(WindowLiveResize.self) private var liveResize

    let pages: [SettingsPage]
    let selected: SettingsPage
    let hasUnseenKeepsakes: Bool
    let isFrozen: Bool
    let select: (SettingsPage) -> Void

    @State private var hoveredIndex: Int?

    private var hoverAnimation: Animation? {
        if liveResize.isActive || reduceMotion { return nil }
        return .smooth(duration: 0.22)
    }

    var body: some View {
        Group {
            if pages.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("No results")
                        .font(.ui(.body, weight: .semibold))
                        .foregroundStyle(Chrome.primaryText.opacity(0.92))
                    Text("Try a setting or a provider name.")
                        .font(.ui(.subheadline))
                        .foregroundStyle(Chrome.secondaryText)
                }
                .padding(.horizontal, 8)
                .padding(.top, 14)
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ZStack(alignment: .topLeading) {
                    VStack(alignment: .leading, spacing: SettingsSidebarMetrics.rowSpacing) {
                        ForEach(Array(pages.enumerated()), id: \.element.id) { index, item in
                            let showsUpdateDot = item == .about && UpdateChecker.shared.updateAvailable
                            SettingsPlainSidebarRow(
                                page: item,
                                isSelected: selected == item,
                                hoverDistance: hoveredIndex.map { abs($0 - index) },
                                showsDangerDot: item == .conversation && LidSleepController.shared.isSleepDisabled,
                                showsUpdateDot: showsUpdateDot,
                                showsKeepsakeDot: item == .about && !showsUpdateDot && hasUnseenKeepsakes
                            ) {
                                select(item)
                            }
                        }
                    }
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let location):
                            let pitch = SettingsSidebarMetrics.pitch
                            let totalHeight = CGFloat(pages.count) * pitch - SettingsSidebarMetrics.rowSpacing
                            guard location.y >= 0, location.y <= totalHeight else {
                                if hoveredIndex != nil { hoveredIndex = nil }
                                return
                            }
                            let index = min(max(0, Int(floor(location.y / pitch))), pages.count - 1)
                            if hoveredIndex != index { hoveredIndex = index }
                        case .ended:
                            if hoveredIndex != nil { hoveredIndex = nil }
                        }
                    }

                    tickScale
                        .opacity(hoveredIndex == nil ? 0 : 1)
                        .allowsHitTesting(false)
                }
                .animation(hoverAnimation, value: hoveredIndex)
                .animation(hoverAnimation, value: selected)
            }
        }
        .padding(.horizontal, Chrome.listInset)
        .padding(.top, 4)
        .padding(.bottom, 8)
        .allowsHitTesting(!isFrozen)
    }

    private var tickScale: some View {
        let rowHeight = Chrome.rowHeight
        let pitch = SettingsSidebarMetrics.pitch
        return ZStack(alignment: .topLeading) {
            ForEach(Array(pages.enumerated()), id: \.element.id) { index, item in
                let isSelected = selected == item
                let distance = hoveredIndex.map { abs($0 - index) }
                let isHovered = distance == 0
                let width: CGFloat = if isHovered {
                    14
                } else if isSelected {
                    11
                } else if distance == 1 {
                    9
                } else {
                    5.5
                }
                let style: AnyShapeStyle = if isSelected && !isHovered {
                    AnyShapeStyle(Chrome.accent)
                } else if isHovered {
                    AnyShapeStyle(.primary.opacity(0.95))
                } else if distance == 1 {
                    AnyShapeStyle(.primary.opacity(0.52))
                } else {
                    AnyShapeStyle(.primary.opacity(0.28))
                }
                RoundedRectangle(cornerRadius: 1, style: .continuous)
                    .fill(style)
                    .frame(width: width, height: SettingsSidebarMetrics.tickHeight)
                    .offset(y: CGFloat(index) * pitch + (rowHeight - SettingsSidebarMetrics.tickHeight) / 2)

                if index < pages.count - 1 {
                    RoundedRectangle(cornerRadius: 0.75, style: .continuous)
                        .fill(.primary.opacity(0.16))
                        .frame(width: 3, height: SettingsSidebarMetrics.minorTickHeight)
                        .offset(y: CGFloat(index) * pitch + rowHeight + (SettingsSidebarMetrics.rowSpacing - SettingsSidebarMetrics.minorTickHeight) / 2)
                }
            }
        }
        .padding(.leading, 2)
        .accessibilityHidden(true)
    }
}

private struct SettingsPlainSidebarRow: View {
    let page: SettingsPage
    let isSelected: Bool
    let hoverDistance: Int?
    var showsDangerDot: Bool = false
    let showsUpdateDot: Bool
    let showsKeepsakeDot: Bool
    let action: () -> Void

    private var isHovered: Bool { hoverDistance == 0 }

    private var textScale: CGFloat {
        guard let hoverDistance else { return 1 }
        switch hoverDistance {
        case 0: return 1.09
        case 1: return 1.035
        default: return 1
        }
    }

    private var textOffset: CGFloat {
        guard let hoverDistance else { return 0 }
        switch hoverDistance {
        case 0: return 4
        case 1: return 1.5
        default: return 0
        }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Chrome.rowCornerRadius, style: .continuous)
        Button(action: action) {
            HStack(spacing: 8) {
                Text(verbatim: Chrome.localized(page.title))
                    .font(.ui(.body, weight: isSelected || isHovered ? .medium : .regular))
                    .foregroundStyle(Chrome.primaryText.opacity(isSelected || isHovered ? 1 : 0.88))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .scaleEffect(textScale, anchor: .leading)
                    .offset(x: textOffset)
                Spacer(minLength: 4)
                if showsDangerDot {
                    LidSleepDisabledDot(inline: true)
                } else if showsUpdateDot {
                    UpdateAvailableDot(inline: true)
                } else if showsKeepsakeDot {
                    Circle()
                        .fill(Chrome.accent)
                        .frame(width: 6, height: 6)
                        .accessibilityHidden(true)
                }
            }
            .padding(.leading, SettingsSidebarMetrics.textLeading)
            .padding(.trailing, Chrome.rowHorizontalPadding)
            .frame(height: Chrome.rowHeight)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .background {
            shape.fill(isSelected ? Chrome.overlay(0.12) : (isHovered ? Chrome.overlay(0.05) : .clear))
        }
        .accessibilityAddTraits(isSelected ? [.isSelected, .isButton] : .isButton)
    }
}

struct SettingsDetail: View {
    let page: SettingsPage
    @State private var contentReady = false

    var body: some View {
        SettingsPageScroll(page: page, contentReady: contentReady)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onAppear {
                guard !contentReady else { return }
                DispatchQueue.main.async {
                    contentReady = true
                }
            }
    }
}

private struct SettingsPageScroll: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var keepsakeOverlayShown = false
    let page: SettingsPage
    let contentReady: Bool
    @State private var displayedPage: SettingsPage
    @State private var ignoringProgrammaticScrollReset = false
    @State private var archiveFilter = ArchiveFilter()
    @State private var appliedArchiveSearchRevision: UInt64 = 0
    @State private var scrollChrome = ChromeScrollModel()
    @State private var stickyContext = SettingsScrollOffset()
    @State private var scrollPosition = ScrollPosition()
    @State private var scrollTracker = SettingsScrollTracker()

    init(page: SettingsPage, contentReady: Bool) {
        self.page = page
        self.contentReady = contentReady
        _displayedPage = State(initialValue: page)
    }

    var body: some View {
        pageScroll
        .onDisappear { scrollTracker.end() }
        .onChange(of: page, initial: true) { _, newPage in
            if displayedPage == newPage {
                scrollChrome.update(travel: 0)
                stickyContext.travel = 0
                stickyContext.scrollRequest = nil
                applyArchiveFilter(for: newPage)
            } else {
                let wasScrolled = abs(stickyContext.travel) > 0.5
                // Reset the reused scroll view's position and swap the page stack in one
                // unanimated transaction so a lazy page is never laid out past its end.
                withTransaction(Transaction(animation: nil)) {
                    scrollTracker.end()
                    ignoringProgrammaticScrollReset = wasScrolled
                    scrollChrome.update(travel: 0)
                    stickyContext.travel = 0
                    stickyContext.scrollRequest = nil
                    keepsakeOverlayShown = false
                    applyArchiveFilter(for: newPage)
                    scrollPosition.scrollTo(edge: .top)
                    displayedPage = newPage
                }
            }
        }
        .onChange(of: SettingsNavigation.shared.archiveSearchRevision) { _, revision in
            guard page == .archive,
                  let pendingQuery = SettingsNavigation.shared.consumePendingArchiveSearchQuery() else {
                return
            }
            appliedArchiveSearchRevision = revision
            archiveFilter = ArchiveFilter(query: pendingQuery)
        }
    }

    private func applyArchiveFilter(for targetPage: SettingsPage) {
        let navigation = SettingsNavigation.shared
        if targetPage == .archive, let pendingQuery = navigation.consumePendingArchiveSearchQuery() {
            appliedArchiveSearchRevision = navigation.archiveSearchRevision
            archiveFilter = ArchiveFilter(query: pendingQuery)
        } else if targetPage != .archive {
            navigation.clearPendingArchiveSearch()
            archiveFilter = ArchiveFilter()
        } else if appliedArchiveSearchRevision != navigation.archiveSearchRevision {
            archiveFilter = ArchiveFilter()
        }
    }

    private var contentTopInset: CGFloat {
        Chrome.chromeTopPadding + Chrome.capsuleHeight + 16
    }

    /// Providers and Models own `StickySidebarRow` and their own inner `LazyVStack` (plus
    /// `ScrollViewReader` on Models), so they keep an eager outer stack while the remaining
    /// multi-section pages defer off-screen sections lazily.
    private var usesLazyPageStack: Bool {
        displayedPage != .providers && displayedPage != .models
    }

    @ViewBuilder
    private var pageStack: some View {
        if usesLazyPageStack {
            LazyVStack(alignment: .leading, spacing: Chrome.pageSectionSpacing) {
                if contentReady {
                    pageContent
                }
            }
        } else {
            VStack(alignment: .leading, spacing: Chrome.pageSectionSpacing) {
                if contentReady {
                    pageContent
                }
            }
        }
    }

    private var pageScroll: some View {
        ScrollView {
            pageStack
                .id(displayedPage)
                .environment(\.chromeSectionHeaderSpacing, Chrome.pageSectionHeaderSpacing)
                .frame(maxWidth: 680, alignment: .leading)
                .padding(.horizontal, Chrome.contentHorizontalPadding * 2)
                .frame(maxWidth: .infinity)
                .padding(.top, contentTopInset)
                .padding(.bottom, Chrome.contentHorizontalPadding * 2)
                .coordinateSpace(.named(SettingsStickyCoordinates.space))
                .environment(\.settingsStickyContext, stickyContext)
                .onChange(of: contentTopInset, initial: true) { _, inset in
                    stickyContext.topInset = inset + 8
                }
                .allowsHitTesting(!scrollTracker.isFrozen)
        }
        .scrollPosition($scrollPosition)
        .onChange(of: stickyContext.scrollRequest) { _, request in
            guard let request else { return }
            stickyContext.scrollRequest = nil
            // One unanimated update: scrolling a frame before the swap shows the page jump twice.
            withTransaction(Transaction(animation: nil)) {
                scrollPosition.scrollTo(y: request.y)
                request.then()
            }
        }
        .onPreferenceChange(KeepsakeOverlayPreference.self) { keepsakeOverlayShown = $0 }
        // The expanded keepsake is placed at the card's frame; scrolling would separate them.
        .scrollDisabled(keepsakeOverlayShown)
        .scrollIndicators(.never)
        .onScrollGeometryChange(for: CGFloat.self, of: Self.travel) { oldTravel, travel in
            if ignoringProgrammaticScrollReset {
                if abs(travel) <= 0.5 {
                    ignoringProgrammaticScrollReset = false
                } else if travel > oldTravel {
                    ignoringProgrammaticScrollReset = false
                    scrollTracker.note()
                }
            } else {
                scrollTracker.note()
            }
            scrollChrome.update(travel: travel)
            stickyContext.travel = travel
        }
        .onScrollPhaseChange { _, phase in
            if phase == .interacting {
                ignoringProgrammaticScrollReset = false
                scrollTracker.note()
            } else {
                scrollTracker.coast()
            }
        }
        .chromeEdgeFade(scrollChrome)
        .overlay(alignment: .top) {
            if pageHasChromeControls {
                SettingsPageChrome(page: displayedPage)
                    .opacity(keepsakeOverlayShown ? 0 : 1)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.5), value: keepsakeOverlayShown)
            }
        }
    }

    private var pageHasChromeControls: Bool {
        displayedPage == .providers || displayedPage == .models || displayedPage == .hydra || displayedPage == .connections
    }

    @ViewBuilder
    private var pageContent: some View {
        switch displayedPage {
        case .appearance: AppearanceSettingsPage()
        case .conversation: ConversationSettingsPage()
        case .providers: ProvidersSettingsPage(query: "")
        case .models: ModelsSettingsPage(query: "")
        case .hydra: HydraSettingsPage(query: "")
        case .connections: ConnectionsSettingsPage(query: "")
        case .archive: StorageSettingsPage(filter: $archiveFilter)
        case .tokenUsage: TokenUsageSettingsPage()
        case .experimental: ExperimentalSettingsPage()
        case .extensions: ExtensionsSettingsPage()
        case .about: VersionSettingsPage()
        case .hushwood: HushwoodStudioPage()
        }
    }

    private nonisolated static func travel(_ geometry: ScrollGeometry) -> CGFloat {
        geometry.contentOffset.y + geometry.contentInsets.top
    }
}

private struct SettingsPageChrome: View {
    let page: SettingsPage

    var body: some View {
        HStack(spacing: 10) {
            Spacer(minLength: 0)
            if page == .providers {
                ProvidersRefreshButton()
            }
        }
        .frame(minHeight: Chrome.capsuleHeight)
        .padding(.horizontal, Chrome.chromeHorizontalPadding)
        .padding(.top, Chrome.chromeTopPadding)
        .pointerStyle(.default)
    }
}

struct SettingsSwitch: View {
    @Binding var isOn: Bool

    var body: some View {
        Toggle("", isOn: $isOn)
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
    }
}

struct ModelChoiceButton<Popover: View>: View {
    let title: String
    let help: String
    let iconName: String?
    let accessibilityLabel: String
    var width: CGFloat? = nil
    var maxWidth: CGFloat = 190
    @Binding var isPresented: Bool
    @ViewBuilder let popover: () -> Popover

    var body: some View {
        Button {
                isPresented = true
            } label: {
                Group {
                    if let width {
                        choiceLabel.frame(width: width, alignment: .leading)
                    } else {
                        // Caps a long title without claiming maxWidth points for a short one, so the
                        // row's detail keeps the width the capsule does not need.
                        choiceLabel.frame(maxWidth: maxWidth)
                    }
                }
                .frame(height: Chrome.capsuleContentHeight)
                .contentShape(Capsule(style: .continuous))
            }
            .buttonStyle(.plain)
            .chromeGlassCapsule()
            .fixedSize()
            .foregroundStyle(Chrome.primaryText)
            .help(Text(verbatim: help))
            .accessibilityLabel(Text(verbatim: Chrome.localized(accessibilityLabel)))
            .accessibilityValue(Text(verbatim: help))
            .popover(isPresented: $isPresented, arrowEdge: .trailing) {
                popover()
                    .frame(width: 360)
                    .presentedChrome()
            }
            .background { NoWindowDragArea() }
    }

    private var choiceLabel: some View {
        HStack(spacing: 6) {
            if let iconName {
                Image(iconName)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 14, height: 14)
            }
            Text(verbatim: title)
                .font(.ui(size: 12.5, weight: .medium))
                .lineLimit(1)
                .truncationMode(.tail)
            if width != nil { Spacer(minLength: 0) }
            Image(systemName: "chevron.down")
                .font(Chrome.chevronFont)
                .foregroundStyle(Chrome.secondaryText)
        }
        .padding(.horizontal, Chrome.capsuleHorizontalPadding)
    }
}

struct NewThreadModelPicker: View {
    @Environment(AppModel.self) private var model
    let selection: NewThreadModelSelection?
    let selectedModelID: String?
    let automaticTitle: String
    let showsAutomaticChoice: Bool
    let allowedProviders: [ProviderKind]?
    let offSelected: Bool
    let selectOff: (() -> Void)?
    let select: (NewThreadModelSelection?) -> Void
    @State private var selectedProvider: ProviderKind?

    init(
        selection: NewThreadModelSelection?,
        selectedModelID: String?,
        initialProvider: ProviderKind?,
        automaticTitle: String = "Last selection",
        showsAutomaticChoice: Bool = true,
        allowedProviders: [ProviderKind]? = nil,
        offSelected: Bool = false,
        selectOff: (() -> Void)? = nil,
        select: @escaping (NewThreadModelSelection?) -> Void
    ) {
        self.selection = selection
        self.selectedModelID = selectedModelID
        self.automaticTitle = automaticTitle
        self.showsAutomaticChoice = showsAutomaticChoice
        self.allowedProviders = allowedProviders
        self.offSelected = offSelected
        self.selectOff = selectOff
        self.select = select
        _selectedProvider = State(initialValue: initialProvider)
    }

    var body: some View {
        let registry: ProviderRegistry = model.providers
        let providers: [ProviderKind] = registry.availableProviders.filter { (kind: ProviderKind) -> Bool in
            allowedProviders?.contains(kind) ?? true
        }
        let provider: ProviderKind? = selectedProvider.flatMap { (kind: ProviderKind) -> ProviderKind? in
            providers.contains(kind) ? kind : nil
        }
        let providerPrompt: String = selectedProvider.map { (kind: ProviderKind) -> String in
            String(format: Chrome.localized("%@ (unavailable)"), kind.displayName)
        } ?? Chrome.localized("Choose a provider")
        let providerLeadOption: [(value: ProviderKind?, title: String)] = provider == nil ? [(value: nil, title: providerPrompt)] : []
        let providerOptions: [(value: ProviderKind?, title: String)] = providerLeadOption
            + providers.map { (kind: ProviderKind) -> (value: ProviderKind?, title: String) in (value: Optional(kind), title: kind.displayName) }
        let keptModelIDs: Set<String> = selectedModelID.map { (id: String) -> Set<String> in Set([id]) } ?? []
        let options: [ModelOption] = provider.map { (kind: ProviderKind) -> [ModelOption] in
            model.pickerModels(for: kind, keeping: keptModelIDs)
        } ?? []
        let selectedOption: ModelOption? = selection?.provider == provider
            ? options.first { (option: ModelOption) -> Bool in option.id == selectedModelID }
            : nil
        let modelTitle: String = selectedOption.map(Self.modelTooltipLabel) ?? Chrome.localized("Choose a model")
        let selectedEffort: String? = selection?.effort.flatMap { (effort: String) -> String? in
            selectedOption?.efforts.contains(effort) == true ? effort : nil
        }
        let effortTitle: String = Chrome.localized(ModelOption.effortTitle(selectedEffort ?? selectedOption?.defaultEffort ?? ""))
        let isLoading: Bool = provider.map { (kind: ProviderKind) -> Bool in registry.loadingCatalogs.contains(kind) } ?? false
        let error: String? = provider.flatMap { (kind: ProviderKind) -> String? in registry.status(kind).catalogError }
        let topPadding: CGFloat = showsAutomaticChoice ? 0 : 6
        VStack(alignment: .leading, spacing: 0) {
            if showsAutomaticChoice {
                automaticChoiceSection
            }
            providerPickerRow(
                providers: providers,
                provider: provider,
                providerPrompt: providerPrompt,
                providerOptions: providerOptions
            )
            modelPickerRow(
                registry: registry,
                provider: provider,
                options: options,
                selectedOption: selectedOption,
                modelTitle: modelTitle
            )
            if let selectedOption, !selectedOption.efforts.isEmpty {
                effortPickerRow(selectedOption: selectedOption, effortTitle: effortTitle)
            }
            catalogStatusSection(
                providers: providers,
                provider: provider,
                options: options,
                isLoading: isLoading,
                error: error
            )
        }
        .padding(.top, topPadding)
        .padding(.bottom, 14)
        .task(id: selectedProvider) {
            guard let provider = selectedProvider, providers.contains(provider), !Task.isCancelled else { return }
            await registry.loadCatalog(provider, force: false)
        }
    }

    @ViewBuilder
    private var automaticChoiceSection: some View {
        let isSpecificSelected: Bool = selection != nil && !offSelected
        PopoverItem(automaticTitle, isChecked: selection == nil && !offSelected) {
            select(nil)
        }
        .padding(.horizontal, 6)
        .padding(.top, 6)
        if let selectOff {
            PopoverItem("Off", isChecked: offSelected, action: selectOff)
                .padding(.horizontal, 6)
        }
        Divider()
            .padding(.horizontal, 14)
            .padding(.vertical, 5)
        // Shares the Last selection row's checkmark column so the two choices read as peers.
        HStack(spacing: 8) {
            Image(systemName: "checkmark")
                .font(.ui(.subheadline, weight: .semibold))
                .foregroundStyle(Chrome.primaryText)
                .opacity(isSpecificSelected ? 1 : 0)
                .frame(width: 14)
            Text(verbatim: Chrome.localized("Specific model"))
                .font(.ui(.subheadline, weight: .semibold))
                .foregroundStyle(Chrome.secondaryText)
        }
        .padding(.leading, 14)
        .padding(.top, 2)
        .padding(.bottom, 3)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Specific model"))
        .accessibilityAddTraits(isSpecificSelected ? [.isHeader, .isSelected] : .isHeader)
    }

    private func providerPickerRow(
        providers: [ProviderKind],
        provider: ProviderKind?,
        providerPrompt: String,
        providerOptions: [(value: ProviderKind?, title: String)]
    ) -> some View {
        let displayTitle: String = provider?.displayName ?? providerPrompt
        return editorRow("Provider") {
            GlassPickerButton(
                options: providerOptions,
                selection: Binding<ProviderKind?>(
                    get: { provider },
                    set: { (chosen: ProviderKind?) in if let chosen { selectedProvider = chosen } }
                ),
                asset: { (kind: ProviderKind?) -> String? in kind?.iconName },
                maxWidth: 190
            )
            .disabled(providers.isEmpty)
            .help(Text(verbatim: displayTitle))
            .accessibilityLabel(Text("Provider"))
            .accessibilityValue(Text(verbatim: displayTitle))
        }
    }

    private func modelPickerRow(
        registry: ProviderRegistry,
        provider: ProviderKind?,
        options: [ModelOption],
        selectedOption: ModelOption?,
        modelTitle: String
    ) -> some View {
        let optionsByID: [String: ModelOption] = Dictionary(
            options.map { (option: ModelOption) -> (String, ModelOption) in (option.id, option) },
            uniquingKeysWith: { (first: ModelOption, _: ModelOption) -> ModelOption in first }
        )
        let modelOptions: [(value: String?, title: String)] = [(value: nil, title: "Choose a model")]
            + options.map { (option: ModelOption) -> (value: String?, title: String) in
                (value: Optional(option.id), title: option.shortName)
            }
        return editorRow("Model") {
            GlassPickerButton(
                options: modelOptions,
                selection: Binding<String?>(
                    get: { selectedOption?.id },
                    set: { (id: String?) in
                        guard let provider, selectedProvider == provider,
                              registry.availableProviders.contains(provider),
                              let id, let option = optionsByID[id] else { return }
                        let effort: String? = selection?.effort.flatMap { (value: String) -> String? in option.efforts.contains(value) ? value : nil }
                        select(NewThreadModelSelection(provider: provider, modelID: id, effort: effort))
                    }
                ),
                maxWidth: 225,
                closedTitle: { (id: String?) -> String in
                    guard let id else { return "Choose a model" }
                    return optionsByID[id]?.label(among: options) ?? id
                },
                section: { (id: String?) -> String? in
                    id.flatMap { (key: String) -> String? in optionsByID[key]?.group?.trimmed.nilIfEmpty }
                }
            )
            .disabled(options.isEmpty)
            .help(Text(verbatim: modelTitle))
            .accessibilityLabel(Text("Model"))
            .accessibilityValue(Text(verbatim: modelTitle))
        }
    }

    private func effortPickerRow(selectedOption: ModelOption, effortTitle: String) -> some View {
        let effortOptions: [(value: String?, title: String)] = [(value: nil, title: "Default")]
            + selectedOption.efforts.map { (effort: String) -> (value: String?, title: String) in (value: Optional(effort), title: ModelOption.effortTitle(effort)) }
        return editorRow("Reasoning effort") {
            GlassPickerButton(
                options: effortOptions,
                selection: Binding<String?>(
                    get: { selection?.effort.flatMap { (effort: String) -> String? in selectedOption.efforts.contains(effort) ? effort : nil } },
                    set: { (effort: String?) in
                        guard let selection else { return }
                        select(NewThreadModelSelection(provider: selection.provider, modelID: selection.modelID, effort: effort))
                    }
                ),
                maxWidth: 190
            )
            .help(Text(verbatim: effortTitle))
            .accessibilityLabel(Text("Reasoning effort"))
            .accessibilityValue(Text(verbatim: effortTitle))
        }
    }

    @ViewBuilder
    private func catalogStatusSection(
        providers: [ProviderKind],
        provider: ProviderKind?,
        options: [ModelOption],
        isLoading: Bool,
        error: String?
    ) -> some View {
        if providers.isEmpty {
            let emptyMessage: String = Chrome.localized(
                showsAutomaticChoice && automaticTitle == "Last selection"
                    ? "No providers available. You can still use Last selection."
                    : "No providers available."
            )
            catalogNote(emptyMessage)
        } else if let provider {
            if isLoading {
                let template: String = Chrome.localized(options.isEmpty ? "Loading %@'s models…" : "Refreshing %@'s models…")
                catalogNote(String(format: template, provider.displayName))
            } else if let error {
                let errorMessage: String = options.isEmpty ? error : String(
                    format: Chrome.localized("Could not refresh %@'s models. You can still use the loaded models.\n%@"),
                    provider.displayName, error
                )
                catalogNote(errorMessage, retryProvider: provider)
            } else if options.isEmpty {
                catalogNote(
                    String(format: Chrome.localized("No models loaded for %@ yet."), provider.displayName),
                    retryProvider: provider
                )
            }
        }
    }

    private static func modelTooltipLabel(_ option: ModelOption) -> String {
        if let group = option.group?.trimmed.nilIfEmpty {
            return "\(option.shortName) · \(group)"
        }
        return option.shortName
    }

    private func editorRow<Control: View>(_ title: String, @ViewBuilder control: () -> Control) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Text(verbatim: Chrome.localized(title))
                .font(.ui(.body))
                .foregroundStyle(Chrome.primaryText)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
            control()
                .layoutPriority(1)
        }
        // Leading inset lines the label up with the titles beside the checkmark column.
        .padding(.leading, 36)
        .padding(.trailing, 14)
        .padding(.vertical, 5)
    }

    private func catalogNote(_ message: String, retryProvider: ProviderKind? = nil) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: message)
                .font(.ui(.subheadline))
                .foregroundStyle(Chrome.secondaryText)
                .lineLimit(nil)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let provider = retryProvider {
                Button("Retry") {
                    Task {
                        let registry = model.providers
                        guard selectedProvider == provider,
                              registry.availableProviders.contains(provider),
                              !registry.loadingCatalogs.contains(provider) else { return }
                        await registry.loadCatalog(provider, force: true)
                    }
                }
                .chromePillButton(.compact)
                .disabled(model.providers.loadingCatalogs.contains(provider))
                .accessibilityLabel(Text(verbatim: String(format: Chrome.localized("Retry loading %@'s models"), provider.displayName)))
            }
        }
        .padding(.leading, 36)
        .padding(.trailing, 14)
        .padding(.top, 8)
    }
}

struct NewThreadDefaultPicker: View {
    @Environment(AppModel.self) private var model
    let selection: NewThreadDefault?
    let selectedModelID: String?
    let initialProvider: ProviderKind?
    let automaticTitle: String
    let showsAutomatic: Bool
    let select: (NewThreadDefault?) -> Void

    init(
        selection: NewThreadDefault?,
        selectedModelID: String?,
        initialProvider: ProviderKind?,
        automaticTitle: String = "Last selection",
        showsAutomatic: Bool = true,
        select: @escaping (NewThreadDefault?) -> Void
    ) {
        self.selection = selection
        self.selectedModelID = selectedModelID
        self.initialProvider = initialProvider
        self.automaticTitle = automaticTitle
        self.showsAutomatic = showsAutomatic
        self.select = select
    }

    var body: some View {
        let registry = model.providers
        let pickerPairs = model.hydraPickerPairs
        let selectedPairID = selection?.pairID
        let isAdaptive = selection?.isAdaptive ?? false

        VStack(alignment: .leading, spacing: 0) {
            NewThreadModelPicker(
                selection: selection?.modelSelection,
                selectedModelID: selectedModelID,
                initialProvider: initialProvider,
                automaticTitle: automaticTitle,
                showsAutomaticChoice: showsAutomatic,
                offSelected: selectedPairID != nil
            ) { chosen in
                if isAdaptive {
                    select(.adaptive(chosen))
                } else {
                    select(chosen.map(NewThreadDefault.model))
                }
            }
            PopoverDivider()
                .padding(.horizontal, 6)
            HStack(alignment: .center, spacing: 8) {
                ChimeraMarkImage()
                    .foregroundStyle(isAdaptive ? Chrome.accent : Chrome.secondaryText)
                    .frame(width: 14, height: 12)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: Chrome.localized("Adaptive sub-agents"))
                        .font(.ui(.body, weight: .medium))
                        .foregroundStyle(Chrome.primaryText)
                        .lineLimit(1)
                    Text(verbatim: Chrome.localized("The lead splits the work into roles and matches each to a model across providers."))
                        .font(.ui(.caption))
                        .foregroundStyle(Chrome.secondaryText)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                SettingsSwitch(isOn: Binding(
                    get: { isAdaptive },
                    set: { on in
                        if on {
                            select(.adaptive(selection?.modelSelection))
                        } else {
                            select(selection?.modelSelection.map(NewThreadDefault.model))
                        }
                    }
                ))
                .accessibilityLabel(Text("Adaptive sub-agents"))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            if !pickerPairs.isEmpty {
                PopoverDivider()
                    .padding(.horizontal, 6)
                PopoverSectionHeader("Preset sub-agents")
                    .padding(.horizontal, 6)
                ForEach(pickerPairs) { pair in
                    PopoverItem(
                        HydraPairSummary.title(pair, registry: registry),
                        detail: pair.customName == nil
                            ? HydraPairSummary.providers(pair)
                            : HydraPairSummary.modelsTitle(pair, registry: registry),
                        leading: AnyView(
                            HydraFusedPairIcon(
                                lead: pair.provider,
                                heads: model.hydraHeadsProvider(of: pair),
                                size: 15,
                                animates: false
                            )
                        ),
                        isChecked: selectedPairID == pair.id,
                        localizesTitle: false
                    ) {
                        select(.pair(pair.id))
                    }
                    .padding(.horizontal, 6)
                }
            }
        }
        .padding(.bottom, 8)
        .frame(width: 360)
    }
}

private struct ProvidersRefreshButton: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ChromeCapsule {
            ChromeIconButton(
                symbol: "arrow.clockwise",
                isEnabled: !model.providers.isRefreshing,
                help: model.providers.isRefreshing ? "Checking providers…" : "Check providers again"
            ) {
                Task { await model.providers.refreshEverything() }
            }
        }
    }
}

/// Shows provider status plus cached, read-only CLI update checks.
/// The one read it starts on its own is each signed-in account's usage limits, which the registry
/// throttles to once a minute, so the numbers are on screen without a trip through a chat.
private struct ProvidersSettingsPage: View {
    @Environment(AppModel.self) private var model
    let query: String
    @State private var selection: ProviderKind?

    var body: some View {
        let settings = model.settings
        let enabled = ProviderGroup.allCases.flatMap(\.providers).filter { settings.isEnabled($0) }
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let visible = enabled.filter { provider in
            if search.isEmpty || provider.displayName.localizedCaseInsensitiveContains(search) {
                return true
            }
            if provider == .tivanoCode {
                return settings.byokEndpoints.contains { $0.name.localizedCaseInsensitiveContains(search) }
            }
            return false
        }
        let selected = selection.flatMap { visible.contains($0) ? $0 : nil }
        VStack(alignment: .leading, spacing: Chrome.pageSectionSpacing) {
            ProviderSelectionSection(settings: settings)
            if !enabled.isEmpty {
                StickySidebarRow(
                    alignment: .providerCardTop,
                    spacing: Chrome.sectionSpacing,
                    sidebarWidth: ProviderListColumn.railWidth
                ) { select in
                    ProviderListColumn(providers: visible, selected: selected) { provider in
                        select { selection = provider }
                    }
                } detail: {
                    if let selected {
                        providerCard(for: selected, alignsCardTop: true)
                            .id(selected)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else if !visible.isEmpty {
                        LazyVStack(alignment: .leading, spacing: Chrome.unitSpacing) {
                            ForEach(visible) { provider in
                                providerCard(for: provider, alignsCardTop: provider == visible.first)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
        .task {
            try? await Task.sleep(for: .milliseconds(220))
            guard !Task.isCancelled else { return }
            await model.providers.checkCLIUpdates(freshness: ProviderRegistry.cliCheckFreshnessOnOpen)
        }
    }

    @ViewBuilder
    private func providerCard(for provider: ProviderKind, alignsCardTop: Bool) -> some View {
        if provider == .tivanoCode {
            TivanoCodeSettingsSection()
                .modifier(ProviderCardTopAlignment(enabled: alignsCardTop))
        } else {
            ProviderSettingsSection(
                provider: provider,
                alignsCardTop: alignsCardTop,
                onOpenTivanoCode: {
                    model.settings.setEnabled(true, for: .tivanoCode)
                    selection = .tivanoCode
                }
            )
        }
    }
}

private enum ProviderListStatus {
    case ready, attention, notInstalled

    var title: String {
        switch self {
        case .ready: "Ready"
        case .attention: "Needs attention"
        case .notInstalled: "Not installed"
        }
    }

    var color: Color {
        switch self {
        case .ready: Chrome.success
        case .attention: Chrome.warning
        case .notInstalled: Chrome.secondaryText.opacity(0.5)
        }
    }
}

private extension VerticalAlignment {
    /// The top of each column's first card, so the provider list and its detail start level.
    enum ProviderCardTop: AlignmentID {
        static func defaultValue(in context: ViewDimensions) -> CGFloat { context[.top] }
    }

    static let providerCardTop = VerticalAlignment(ProviderCardTop.self)
}

private struct ProviderListColumn: View {
    static let railWidth: CGFloat = SettingsIconRail.railWidth

    @Environment(AppModel.self) private var model
    let providers: [ProviderKind]
    let selected: ProviderKind?
    let select: (ProviderKind?) -> Void

    private var groupedProviders: [(group: ProviderGroup, providers: [ProviderKind])] {
        ProviderGroup.allCases.compactMap { group in
            let matched = group.providers.filter { providers.contains($0) }
            return matched.isEmpty ? nil : (group, matched)
        }
    }

    var body: some View {
        let allRow = SettingsIconRailRow(
            id: "all",
            title: "All providers",
            titleIsVerbatim: false,
            isSelected: selected == nil,
            action: { select(nil) }
        ) {
            SidebarSymbol("square.grid.2x2")
                .foregroundStyle(Chrome.primaryText.opacity(selected == nil ? 1 : 0.92))
        }
        let sections = [SettingsIconRailSection(id: "all", rows: [allRow])]
            + groupedProviders.map { entry in
                SettingsIconRailSection(
                    id: entry.group.id,
                    title: nil,
                    rows: entry.providers.map(row)
                )
            }
        SettingsIconRail(
            sections: sections,
            emptyTitle: providers.isEmpty ? Chrome.localized("No matching providers") : nil
        )
        .alignmentGuide(.providerCardTop) { $0[.top] }
    }

    private func row(_ provider: ProviderKind) -> SettingsIconRailRow {
        let status = visibleStatus(provider)
        let dot = status.map {
            SettingsIconRailRow.StatusDot(color: $0.color, accessibilityLabel: Chrome.localized($0.title))
        }
        return SettingsIconRailRow(
            id: provider.id,
            title: provider.displayName,
            titleIsVerbatim: true,
            statusDot: dot,
            accessoryWidth: 14,
            isSelected: selected == provider,
            action: { select(provider) }
        ) {
            ProviderIcon(provider: provider, size: Chrome.symbolSize)
        } accessory: {
            if let status {
                Circle()
                    .fill(status.color)
                    .frame(width: 6, height: 6)
                    .accessibilityLabel(Text(verbatim: Chrome.localized(status.title)))
            }
        }
    }

    private func visibleStatus(_ provider: ProviderKind) -> ProviderListStatus? {
        guard !model.providers.status(provider).isChecking else { return nil }
        return listStatus(provider)
    }

    private func listStatus(_ provider: ProviderKind) -> ProviderListStatus {
        let status = model.providers.status(provider)
        guard status.isInstalled else { return .notInstalled }
        if !status.isSignedIn { return .attention }
        switch model.providers.cliUpdates[provider]?.phase {
        case .available, .failed: return .attention
        default: return .ready
        }
    }
}

private struct ProviderCardTopAlignment: ViewModifier {
    let enabled: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            content.alignmentGuide(.providerCardTop) { $0[.top] }
        } else {
            content
        }
    }
}

private struct ProviderSettingsSection: View {
    @Environment(AppModel.self) private var model
    let provider: ProviderKind
    var alignsCardTop = false
    var onOpenTivanoCode: (() -> Void)? = nil

    @State private var apiKey = ""
    @State private var showsAPIKey = false
    @State private var keyCheck: Task<Void, Never>?
    @State private var signInTask: Task<Void, Never>?
    @State private var signInError: String?

    private var apiKeyDetail: String {
        let settings = model.settings
        if let error = settings.apiKeyStoreErrors[provider] {
            return String(format: Chrome.localized("Couldn't save to your Keychain (%@). The key works until you quit Tivano; enter it again to retry."), error)
        }
        if apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           case .environment(let name) = settings.apiKeySource(for: provider) {
            return String(format: Chrome.localized("Using %@ from your shell environment."), name)
        }
        return String(format: Chrome.localized("Instead of “%@”: a Studio key from %@, stored in your Keychain and handed to the CLI."), provider.loginCommand, provider.apiKeySource ?? Chrome.localized("the provider dashboard"))
    }

    var body: some View {
        let settings: AppSettings = model.settings
        let registry: ProviderRegistry = model.providers
        let status: ProviderStatus = registry.status(provider)
        let showsUsage: Bool = settings.showsProviderUsage
            && (PlanLimitsReader.exposesLimits(provider, endpoints: settings.byokEndpoints)
                || CreditsReader.exposesCredits(provider, endpoints: settings.byokEndpoints))
            && status.isInstalled && status.auth != .signedOut
        let showsSignIn: Bool = !status.isChecking && status.isInstalled && !status.isSignedIn && provider.supportsSignIn
        let updateState: ProviderUpdateViewState? = makeUpdateState(registry: registry, status: status)
        let watchedAPIKeyInput: String? = provider.acceptsAPIKey ? settings.apiKeyInput(for: provider) : nil
        VStack(alignment: .leading, spacing: Chrome.pageSectionHeaderSpacing) {
            Group {
                ChromeCard {
                    cardHeaderRow
                    ChromeRowDivider()
                    cardStatusRow(registry: registry, status: status, updateState: updateState)
                    if showsUsage {
                        cardUsageSection
                    }
                    if provider == .dsh || provider == .minimaxCode, let error = status.catalogError {
                        ChromeRowDivider()
                        ChromeRow(title: "Models", detail: error) {
                            EmptyView()
                        }
                    }
                    if provider.acceptsAPIKey {
                        apiKeySection
                    }
                    if updateState != nil {
                        cliManagementRows(registry: registry, status: status, showsSignIn: showsSignIn)
                    }
                }
                .modifier(ProviderCardTopAlignment(enabled: alignsCardTop))
            }
        }
        .onDisappear { signInTask?.cancel() }
        .onAppear {
            if provider.acceptsAPIKey { apiKey = settings.apiKeyInput(for: provider) }
        }
        .onChange(of: showsUsage, initial: true) { (_: Bool, shows: Bool) in
            // Fires once when the page opens on a signed-in account and again when a check signs
            // one in. Sections are eager, so scrolling never re-fires it, and the registry hands
            // back what it read within the last minute instead of asking the provider again.
            guard shows else { return }
            registry.refreshPlanLimits(provider)
            registry.refreshCredits(provider)
        }
        .onChange(of: settings.isEnabled(provider)) { (_: Bool, enabled: Bool) in
            registry.cliMonitoringChanged(provider)
            if provider == .dsh, enabled {
                Task {
                    await registry.refresh(provider)
                    await registry.loadCatalog(provider)
                }
            }
        }
        .onChange(of: apiKey) { (_: String, value: String) in
            handleAPIKeyEdit(value, settings: settings, registry: registry)
        }
        .onChange(of: watchedAPIKeyInput) { (_: String?, value: String?) in
            guard let value, value != apiKey else { return }
            apiKey = value
        }
    }

    private func makeUpdateState(
        registry: ProviderRegistry,
        status: ProviderStatus
    ) -> ProviderUpdateViewState? {
        guard !provider.isAPIKeyBased else { return nil }
        let update = registry.cliUpdates[provider]
        let monitoringEnabled = registry.monitorsCLIUpdates(provider)
        let phase: ProviderUpdateViewState.Phase
        switch update?.phase {
        case .checking: phase = .checking
        case .current: phase = .current
        case nil: phase = monitoringEnabled ? .checking : .current
        case .available: phase = .available
        case .waiting: phase = .waiting
        case .updating: phase = .updating
        case .updated: phase = .updated
        case .failed: phase = .failed
        }
        let terminalUpdateCommand: String? = provider == .minimaxCode ? "mcode update" : nil
        return ProviderUpdateViewState(
            phase: phase,
            installed: update?.installed ?? status.version,
            latest: update?.latest,
            command: update?.channel?.command ?? terminalUpdateCommand,
            error: update?.error,
            updateFailed: update?.updateFailed ?? false,
            monitoringEnabled: monitoringEnabled,
            channelKnown: update?.channel != nil,
            terminalUpdateCommand: terminalUpdateCommand
        )
    }

    private var cardHeaderRow: some View {
        ProviderCardHeader(provider: provider, subtitle: provider.routeSummary)
    }

    private func cardStatusRow(
        registry: ProviderRegistry,
        status: ProviderStatus,
        updateState: ProviderUpdateViewState?
    ) -> some View {
        let statusTitle: String = Chrome.localized(status.isChecking ? "Checking…" : status.summary)
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: statusTitle)
                    .font(.ui(size: 13))
                if status.isInstalled, let updateState {
                    ProviderUpdateSubtitle(state: updateState)
                }
            }
            Spacer()
            if status.isInstalled, let updateState {
                ProviderUpdateAction(
                    state: updateState,
                    onCheck: { Task { await registry.checkCLIUpdate(provider, force: true) } },
                    onUpdate: {
                        if let terminalCommand = updateState.terminalUpdateCommand {
                            let arguments = Array(terminalCommand.split(whereSeparator: \.isWhitespace).dropFirst().map(String.init))
                            ProviderTerminalActions.shared.launch(
                                provider: provider,
                                arguments: arguments,
                                fallbackCommand: terminalCommand,
                                registry: registry
                            )
                        } else {
                            Task { await registry.updateCLI(provider) }
                        }
                    }
                )
            }
        }
        .padding(.leading, 16)
        .padding(.trailing, Chrome.rowControlTrailingPadding)
        .padding(.vertical, 11)
    }

    @ViewBuilder
    private var cardUsageSection: some View {
        ChromeRowDivider()
        VStack(alignment: .leading, spacing: 14) {
            if PlanLimitsReader.exposesLimits(provider, endpoints: model.settings.byokEndpoints) {
                PlanLimitsView(provider: provider)
            }
            if CreditsReader.exposesCredits(provider, endpoints: model.settings.byokEndpoints) {
                CreditsView(provider: provider)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private var apiKeySection: some View {
        let placeholder: String = Chrome.localized("sk-…")
        let toggleHelp: String = Chrome.localized(showsAPIKey ? "Hide the API key" : "Show the API key")
        ChromeRowDivider()
        ChromeRow(
            title: "API key (optional)",
            detail: apiKeyDetail
        ) {
            HStack(spacing: 8) {
                Group {
                    if showsAPIKey {
                        TextField("", text: $apiKey, prompt: Text(verbatim: placeholder))
                    } else {
                        SecureField("", text: $apiKey, prompt: Text(verbatim: placeholder))
                    }
                }
                .textFieldStyle(.roundedBorder)
                .font(.ui(size: 12, design: .monospaced))
                .frame(width: 200)
                Button {
                    showsAPIKey.toggle()
                } label: {
                    Image(systemName: showsAPIKey ? "eye.slash" : "eye")
                        .font(.ui(size: 12))
                }
                .buttonStyle(.plain)
                .foregroundStyle(Chrome.secondaryText)
                .help(Text(verbatim: toggleHelp))
                .accessibilityLabel(Text(verbatim: toggleHelp))
            }
        }
    }

    @ViewBuilder
    private func cliManagementRows(
        registry: ProviderRegistry,
        status: ProviderStatus,
        showsSignIn: Bool
    ) -> some View {
        if !status.isChecking && !status.isInstalled {
            ChromeRowDivider()
            ChromeRow(title: "Install", detail: installDetail) {
                Link(destination: provider.installURL) {
                    Text(verbatim: String(format: Chrome.localized("Get %@"), provider.displayName))
                }
                .chromePillButton()
            }
        } else if showsSignIn {
            ChromeRowDivider()
            let rowDetail: String = if provider == .minimaxCode {
                if let authMessage = status.authMessage, !authMessage.isEmpty {
                    Chrome.localized(authMessage)
                } else {
                    "Run mcode login to sign in, or mcode login --region global for Global accounts."
                }
            } else {
                signInDetail(registry: registry)
            }
            ChromeRow(title: "Sign in", detail: rowDetail) {
                if provider == .dsh {
                    HStack(spacing: 8) {
                        if registry.signingIn == .dsh {
                            ProgressView().controlSize(.mini)
                            Button("Cancel") { signInTask?.cancel() }
                                .chromePillButton()
                                .disabled(signInTask == nil)
                        } else {
                            Button {
                                signInError = nil
                                signInTask = Task {
                                    signInError = await registry.signIn(provider)
                                    signInTask = nil
                                }
                            } label: {
                                Text(verbatim: Chrome.localized("Sign in"))
                            }
                            .chromePillButton()
                            .disabled(registry.signingIn != nil)
                        }
                    }
                } else {
                    Button {
                        ProviderTerminalActions.shared.launchSignIn(for: provider, registry: registry)
                    } label: {
                        Text(verbatim: Chrome.localized("Sign in"))
                    }
                    .chromePillButton()
                }
            }
        } else if provider == .zcode && !status.isChecking && status.isInstalled && !status.isSignedIn {
            ChromeRowDivider()
            ChromeRow(title: "Sign in", detail: "Add your GLM Coding Plan key to the Z.ai endpoint in Tivano Code.") {
                Button {
                    onOpenTivanoCode?()
                } label: {
                    Text(verbatim: Chrome.localized("Open Tivano Code"))
                }
                .chromePillButton()
            }
        }
    }

    private var installDetail: String {
        if provider == .zcode {
            return Chrome.localized("ZCode is not installed. Install the ZCode app, then click Check providers again at the top right.")
        }
        let missing: String
        if provider == .dsh {
            missing = Chrome.localized("DeepSeek Harness was not found on your PATH. Install the DeepSeek Harness app or CLI, then click Check providers again at the top right.")
        } else if provider == .codex, CodexSession.hasDesktopArtifacts() {
            missing = String(
                format: Chrome.localized("Codex CLI was not found on your PATH. Tivano uses the Codex CLI (separate from the Codex app) - run `%@` in Terminal or click Get Codex, then click Check providers again."),
                provider.installCommand ?? ""
            )
        } else {
            let base: String
            if let cmd = provider.installCommand {
                base = String(
                    format: Chrome.localized("%@ was not found on your PATH. Run `%@` in Terminal or install it from the link on the right, then click Check providers again."),
                    provider.displayName,
                    cmd
                )
            } else {
                base = String(
                    format: Chrome.localized("%@ was not found on your PATH. Install it from the link on the right, then click Check providers again."),
                    provider.displayName
                )
            }
            if provider == .grok {
                missing = base + " " + Chrome.localized("Cursor CLI is now part of Grok Build. If you used it, run `cursor-agent update --channel grok` in Terminal.")
            } else {
                missing = base
            }
        }
        return LoginEnvironment.diagnostic.map { missing + " " + $0 } ?? missing
    }

    private func signInDetail(registry: ProviderRegistry) -> String {
        guard provider == .dsh else {
            return signInError ?? "Click Sign in on the right."
        }
        if registry.signingIn == .dsh {
            return "Waiting for you to sign in to DeepSeek Harness…"
        }
        if let signInError {
            return signInError
        }
        return DshCLI.installedDesktopApp() != nil
            ? "Opens DeepSeek Harness to sign in to your DeepSeek account."
            : "Opens your browser to sign in to your DeepSeek account."
    }

    private func handleAPIKeyEdit(_ value: String, settings: AppSettings, registry: ProviderRegistry) {
        // Only an edit counts: loading the stored key into the field must not save or check it.
        guard provider.acceptsAPIKey, value != settings.apiKeyInput(for: provider) else { return }
        settings.setAPIKeyInput(value, for: provider)
        keyCheck?.cancel()
        keyCheck = Task {
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            await registry.refresh(provider)
            await registry.loadCatalog(provider, force: true)
        }
    }
}

/// Which archived chats the storage page shows, kept by the settings scroll so it resets
/// when the page changes; its search field and Delete all act on the same rows.
struct ArchiveFilter: Equatable {
    enum ChatType: CaseIterable {
        case all, chats, heads

        var title: String {
            switch self {
            case .all: "All chats"
            case .chats: "Chats"
            case .heads: "Sub-agents"
            }
        }
    }

    enum ProjectScope: Hashable {
        case all, project(UUID), none
    }

    var query = ""
    var chatType: ChatType = .all
    var project: ProjectScope = .all

    var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    var isActive: Bool { !trimmedQuery.isEmpty || chatType != .all || project != .all }

    /// The archive's projects, by name, for the project picker and the groups.
    static func projects(in archived: [ChatThread], from all: [Project]) -> [Project] {
        let ids = Set(archived.compactMap(\.projectID))
        return all.filter { ids.contains($0.id) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func scope(of thread: ChatThread, known: Set<UUID>) -> ProjectScope {
        thread.projectID.flatMap { known.contains($0) ? .project($0) : nil } ?? .none
    }

    func matchesSearch(_ thread: ChatThread) -> Bool {
        let search = trimmedQuery
        guard !search.isEmpty else { return true }
        if thread.displayTitle.range(of: search, options: [.caseInsensitive, .diacriticInsensitive]) != nil {
            return true
        }
        if let info = thread.hydra {
            if info.persona.name.range(of: search, options: [.caseInsensitive, .diacriticInsensitive]) != nil {
                return true
            }
            if info.task.range(of: search, options: [.caseInsensitive, .diacriticInsensitive]) != nil {
                return true
            }
        }
        return false
    }

    func matchesSearch(_ thread: ChatThread, bodyMatchedIDs: Set<UUID>) -> Bool {
        matchesSearch(thread) || bodyMatchedIDs.contains(thread.id)
    }

    func matchesSearch(_ thread: ChatThread, textMatchedIDs: Set<UUID>, bodyMatchedIDs: Set<UUID> = []) -> Bool {
        trimmedQuery.isEmpty || textMatchedIDs.contains(thread.id) || bodyMatchedIDs.contains(thread.id)
    }

    func apply(to archived: [ChatThread], known: Set<UUID>, textMatchedIDs: Set<UUID>? = nil) -> [ChatThread] {
        archived.filter { thread in
            let matchesType = chatType == .all || (chatType == .heads ? thread.isHydraHead : !thread.isHydraHead)
            let matchesProject = project == .all || project == Self.scope(of: thread, known: known)
            let matchesText = textMatchedIDs.map { trimmedQuery.isEmpty || $0.contains(thread.id) } ?? matchesSearch(thread)
            return matchesType && matchesProject && matchesText
        }
    }
}
