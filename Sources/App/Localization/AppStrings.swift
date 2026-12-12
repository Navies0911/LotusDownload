import Foundation
import SwiftUI

/// User-selectable app language override supporting System, Simplified Chinese, and English.
enum AppLanguage: String, CaseIterable, Identifiable {
    case system
    case zhHans = "zh-Hans"
    case english = "en"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .system: return "System / 跟随系统"
        case .zhHans: return "简体中文"
        case .english: return "English"
        }
    }

    var isChinese: Bool {
        switch self {
        case .zhHans:
            return true
        case .english:
            return false
        case .system:
            return Locale.preferredLanguages.first?.lowercased().hasPrefix("zh") == true
        }
    }
}

/// User-selectable color scheme override supporting System, Light, and Dark modes.
enum AppTheme: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var preferredColorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

/// Clean, strongly-typed bilingual (Chinese / English) localization table.
struct AppStrings {
    let zh: Bool

    init(language: AppLanguage) {
        self.zh = language.isChinese
    }

    func t(_ en: String, _ cn: String) -> String {
        zh ? cn : en
    }

    // Tabs
    var tabDownloads: String { t("Downloads", "下载") }
    var tabBrowser: String { t("Browser", "浏览器") }
    var tabFiles: String { t("Files", "文件") }
    var tabSettings: String { t("Settings", "设置") }

    // Filters
    var filterAll: String { t("All", "全部") }
    var filterActive: String { t("Active", "下载中") }
    var filterCompleted: String { t("Completed", "已完成") }
    var filterFailed: String { t("Failed", "失败") }

    // Common Actions
    var addDownload: String { t("New Download", "新建下载") }
    var pasteURL: String { t("Paste URL", "粘贴链接") }
    var pause: String { t("Pause", "暂停") }
    var resume: String { t("Resume", "继续") }
    var pauseAll: String { t("Pause All", "全部暂停") }
    var resumeAll: String { t("Resume All", "全部继续") }
    var cancel: String { t("Cancel", "取消") }
    var restart: String { t("Restart", "重新下载") }
    var delete: String { t("Delete", "删除") }
    var deleteWithFile: String { t("Delete Task & File", "删除任务与文件") }
    var done: String { t("Done", "完成") }
    var save: String { t("Save", "保存") }
    var start: String { t("Start Download", "开始下载") }
    var share: String { t("Share", "分享") }
    var rename: String { t("Rename", "重命名") }
    var move: String { t("Move", "移动") }
    var copy: String { t("Copy", "复制") }
    var verifySHA256: String { t("Verify SHA256", "校验 SHA256") }

    // Status labels
    func statusLabel(_ raw: String) -> String {
        switch raw {
        case "queued": return t("Queued", "排队中")
        case "probing": return t("Probing", "探测中")
        case "downloading": return t("Downloading", "下载中")
        case "backgroundDownloading": return t("Background", "后台下载")
        case "paused": return t("Paused", "已暂停")
        case "waitingForNetwork": return t("Waiting Network", "等待网络")
        case "verifying": return t("Verifying", "校验中")
        case "completed": return t("Completed", "已完成")
        case "failed": return t("Failed", "失败")
        case "cancelled": return t("Cancelled", "已取消")
        default: return raw
        }
    }

    func priorityLabel(_ raw: Int) -> String {
        switch raw {
        case 2: return t("High", "高")
        case 0: return t("Low", "低")
        default: return t("Normal", "普通")
        }
    }
}
