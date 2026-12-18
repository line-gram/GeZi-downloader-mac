# 鸽子下载（GeZi）macOS 原生版

> 基于 [huaotem-bot/GeZi-downloader v2.4.5](https://github.com/huaotem-bot/GeZi-downloader/releases/tag/v2.4.5) 完整重写的 **macOS 原生应用**（Swift + SwiftUI + AppKit + Apple 原生框架，零第三方运行时依赖）。

## 功能特性

- **四网盘统一支持**：夸克网盘 / UC 网盘 / 阿里云盘 / 迅雷云盘
  - 分享链接智能解析、统一提取码识别、二维码图片识别（macOS `Vision`）
  - 夸克 / UC 免转存直链、迅雷直链识别与四网盘临时转存自动清理
  - 阿里云盘纯 Swift `secp256k1` 设备会话签名 + 三代取链接口回退
  - 迅雷设备签名、`captcha_sign` 10 轮链式 MD5、风控验证码自动初始化
  - 账号按网盘真实 ID 识别，凭据经 `CryptoKit` AES-256-GCM + macOS 钥匙串加密存储
  - 阿里云盘 / 迅雷云盘授权失效显示琥珀色「需续期」胶囊与一键「续期」
- **原生高并发下载引擎（`GeZiDownloadEngine`）**
  - 单文件 POSIX `pwrite` 共写 + 4MB 写合并缓冲 + `fsync` 诚实刷盘
  - 动态 Work-Stealing 切片补尾 + MP4/MKV 首尾优先（支持边下边看）
  - 磁盘介质识别（SSD / 机械盘），机械盘自动限制并发并保护磁头
  - 加密断点续传快照（`.gezi.resume`）、全局限速、失败自动重试、取消即清理
- **macOS 原生界面与体验**
  - 亮色 / 深色 / 跟随系统瞬时切换，还原 v2.4.5 单底色 + 细线分隔设计
  - 顶部灵动岛提示、侧边栏 12 秒自动轮换「小贴士」卡片、横向滚轮连接数选择器（含 `AVAudioEngine` 合成咔哒声）
  - 夸克原生扫码登录（`CoreImage`）与隔离的 `WKWebView` 内嵌网页登录
  - VLC / IINA 边下边播检测、顶部菜单栏状态图标与悬浮小窗、防休眠保护、诊断包导出

## 构建与打包

```bash
# 运行单元测试与本地 Range 下载集成测试
swift test --scratch-path /tmp/gezi-mac-build

# 编译 Release 并生成 dist/鸽子下载.app 与 dist/GeZi-v2.4.5-macOS-arm64.dmg
chmod +x scripts/build_app.sh
./scripts/build_app.sh
```

## 开源协议

遵循上游项目协议，以 **GNU Affero General Public License v3.0 (AGPL-3.0)** 发布，详见 [LICENSE](LICENSE)。
上游作者：Yi Yuan (`huaotem-bot/GeZi-downloader`)。
