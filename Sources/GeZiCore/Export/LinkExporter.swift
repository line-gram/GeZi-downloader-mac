import Foundation

public enum LinkExportFormat: String, CaseIterable, Sendable {
    case plain
    case aria2
    case curl
    case motrixGui

    public var displayName: String {
        switch self {
        case .plain: return "纯直链"
        case .aria2: return "aria2c 命令"
        case .curl: return "curl 命令"
        case .motrixGui: return "Motrix 参数"
        }
    }
}

public enum LinkExporter {
    public static let exportConcurrency = 16

    public static func export(_ links: [DownloadLink], format: LinkExportFormat) -> String {
        guard !links.isEmpty else { return "" }
        var lines: [String] = []

        for item in links {
            let outPath = item.outputPath.replacingOccurrences(of: "\\", with: "/")
            let ua = headerValue(item.headers, name: "User-Agent") ?? defaultUA(for: item.panKind)
            let referer = headerValue(item.headers, name: "Referer") ?? defaultReferer(for: item.panKind)
            let cookie = headerValue(item.headers, name: "Cookie") ?? ""

            switch format {
            case .plain:
                if links.count == 1 {
                    lines.append(item.url)
                } else {
                    let name = outPath.isEmpty ? "(未知文件)" : outPath
                    lines.append("\(name)\t\(item.url)")
                }

            case .aria2:
                var cmd = mkdirPrefix(for: outPath)
                cmd += "aria2c -c -x \(exportConcurrency) -s \(exportConcurrency) \"\(item.url)\""
                if !outPath.isEmpty {
                    cmd += " -o \"\(outPath)\""
                }
                if !ua.isEmpty {
                    cmd += " -U \"\(ua)\""
                }
                cmd += " --header=\"Cookie: \(cookie)\""
                if !referer.isEmpty {
                    cmd += " --header=\"Referer: \(referer)\""
                }
                lines.append(cmd)
                lines.append("")

            case .curl:
                var cmd = mkdirPrefix(for: outPath)
                cmd += "curl -L -C - \"\(item.url)\""
                if !outPath.isEmpty {
                    cmd += " -o \"\(outPath)\""
                }
                if !ua.isEmpty {
                    cmd += " -A \"\(ua)\""
                }
                if !cookie.isEmpty {
                    cmd += " -b \"\(cookie)\""
                }
                if !referer.isEmpty {
                    cmd += " -e \"\(referer)\""
                }
                lines.append(cmd)
                lines.append("")

            case .motrixGui:
                if !lines.isEmpty {
                    lines.append("──────────────────────────────")
                    lines.append("")
                }
                let baseName = (outPath as NSString).lastPathComponent
                lines.append("【文件名】→ 粘到「高级 → 文件名」（留空则自动识别）")
                lines.append(baseName)
                lines.append("")
                lines.append("【链接】→ 粘到「新建任务」最上面的输入框")
                lines.append(item.url)
                lines.append("")
                lines.append("【Referer】→ 粘到「高级 → Referer」")
                lines.append(referer)
                lines.append("")
                lines.append("【Cookie】→ 粘到「高级 → Cookie」   ★必填，不填会 412")
                lines.append(cookie)
                lines.append("")
                lines.append("【User-Agent】→ 粘到「高级 → User-Agent」（可留空，实测不影响）")
                lines.append(ua)
                lines.append("")
            }
        }

        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func mkdirPrefix(for posixPath: String) -> String {
        guard let slashIdx = posixPath.lastIndex(of: "/"), slashIdx > posixPath.startIndex else {
            return ""
        }
        let dir = String(posixPath[..<slashIdx])
        return "mkdir -p \"\(dir)\" && "
    }

    private static func headerValue(_ headers: [String: String], name: String) -> String? {
        for (k, v) in headers where k.caseInsensitiveCompare(name) == .orderedSame {
            return v
        }
        return nil
    }

    private static func defaultUA(for kind: PanKind) -> String {
        switch kind {
        case .quark:
            return "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) quark-cloud-drive/3.14.2 Chrome/112.0.5615.165 Electron/24.1.3.8 Safari/537.36 Channel/pckk_other_ch"
        case .uc:
            return "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) uc-cloud-drive/2.5.20 Chrome/100.0.4896.160 Electron/18.3.5.4-b625457355 Safari/537.36 Channel/pckk_other_ch"
        case .aliyun:
            return "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
        case .xunlei:
            return "ANDROID-com.xunlei.downloadprovider/8.34.0.9718 netWorkType/WIFI appName/ANDROID-com.xunlei.downloadprovider"
        }
    }

    private static func defaultReferer(for kind: PanKind) -> String {
        switch kind {
        case .quark: return "https://pan.quark.cn/"
        case .uc: return "https://drive.uc.cn/"
        case .aliyun: return "https://www.alipan.com/"
        case .xunlei: return "https://pan.xunlei.com/"
        }
    }
}
