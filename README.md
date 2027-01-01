# JMReader

基于 SwiftUI 与 Swift 6 构建的轻量级 iOS 原生 JMComic 漫画阅读与离线下载客户端。客户端直连移动端加密 API，不加载网页端页面，无网页弹窗与插页广告，零第三方依赖（仅使用系统框架）。

## 核心特性

- **原生加密协议与多线路容灾**
  - 原生实现移动端 API 请求签名（MD5）与 `CommonCrypto` AES-256-ECB 响应解密。
  - 支持内置域名池、远端动态域名热更新解密（24 小时缓存）与请求失败自动切换。
  - 设置页与阅读器内均支持 API / 图床 CDN 节点实时测速与手动切换。
- **图片反混淆与缓存校验**
  - 自动按作品 `aid` 与 `scramble_id` 区间还原水平切片拼接图，保持原始像素分辨率。
  - 下载与解码前执行图片魔数校验（JPEG / PNG / GIF / WebP），防止异常错误页写入本地缓存。
  - 支持内存 + 磁盘二级缓存（可调磁盘缓存上限），命中本地离线章节时零网络请求秒开。
- **浏览、发现与精准搜索**
  - 支持首页推荐、排行榜（日/周/月榜等）、分类浏览与随机推荐。
  - 支持关键词、作者、标签搜索、排除词过滤、排序切换与搜索历史。
  - 支持车牌号直达，以及剪贴板 JM 号 / 链接自动识别横幅。
  - 支持作品详情、章节列表、评论浏览/发表/回复/删除、点赞与收藏。
- **沉浸式阅读器**
  - 三种阅读模式：纵向条漫（支持双指缩放、自动滚屏、间距调节）、横向左→右、日漫右→左。
  - 支持夜间画面压暗、底角沉浸状态栏、阅读器内实时切换图床与失败页重试。
- **离线下载与归档导出**
  - 基于 Swift `actor` 的受控并发下载（可调 2–6 并发）、暂停/继续、断点续传、仅 Wi-Fi 下载与完成通知。
  - 支持坏页/缺页完整性扫描与一键增量补下。
  - 开启系统「文件」App 目录共享（`Documents/Comics/`），并支持一键打包导出 `.cbz`（无压缩 STORE 模式，附 `ComicInfo.xml`）或合成 `.pdf`。
- **账号与隐私保护**
  - 支持账号登录（Keychain 持久化会话）、云端收藏/历史同步与每日签到日历（可选自动签到）。
  - 支持 Face ID / Touch ID / 设备密码应用锁与后台切换隐私模糊遮罩。

## 环境要求

- **运行设备**：iOS 17.0+（iPhone / iPad）
- **源码构建**：macOS + Xcode（Swift 6.0）

## 安装方式（无签名 IPA）

前往本仓库 [Releases](https://github.com/Cart042/JMReader/releases) 下载 `JMReader-unsigned.ipa`，使用以下任一方式自签安装：

- **[SideStore](https://github.com/SideStore/SideStore)** / **[AltStore](https://github.com/altstoreio/AltStore)**：导入 `JMReader-unsigned.ipa` 完成签名安装。
- **[LiveContainer](https://github.com/LiveContainer/LiveContainer)**：直接导入无签名 IPA 运行。
- **Xcode 本地编译安装**：克隆仓库后打开 `JMReader.xcodeproj`，在 `Signing & Capabilities` 中选择个人 Apple ID Team 并修改 `Bundle Identifier` 后真机运行。

### LiveContainer 纯容器更新（零 SideStore 名额）

若仅在 LiveContainer（含 LiveContainer + SideStore 合体版）容器内运行 JMReader，可通过以下任一方式完成原地覆盖更新，**不占用 SideStore 3 应用名额**且保留全部本地数据：

- **应用内检查更新 + 分享覆盖（推荐）**：打开「设置 → 应用更新（LiveContainer）」，开启自动检查或手动检查 GitHub Releases 最新版本；检测到新版本后直接在应用内下载 `JMReader-unsigned.ipa` 并通过系统分享导入 LiveContainer 覆盖安装（多任务模式下亦支持一键唤起 `livecontainer://install` 拉取）。
- **LiveContainer 内置软件源**：在 LiveContainer 的 Sources 页面添加以下源链接（亦可在应用设置页一键添加或复制），同时兼容 AltStore / SideStore：
  ```text
  https://github.com/Cart042/JMReader/releases/latest/download/altstore-source.json
  ```
- **发布新版本**：推送 `v*` 标签即可触发 GitHub Actions 自动注入版本号、构建 `JMReader-unsigned.ipa` 并生成发布最新 `altstore-source.json`：
  ```bash
  git tag v1.x.y && git push origin v1.x.y
  ```

## 从源码构建与测试

### 1. 模拟器构建验证

```bash
xcodebuild \
  -project JMReader.xcodeproj \
  -scheme JMReader \
  -destination 'generic/platform=iOS Simulator' \
  clean build
```

### 2. 运行单元测试

单元测试位于 `JMReaderTests/`，覆盖加解密签名、动态域名解析、图片反混淆与缓存、下载与导出、账号及界面逻辑：

```bash
xcodebuild test \
  -project JMReader.xcodeproj \
  -scheme JMReader \
  -destination 'platform=iOS Simulator,name=iPhone 16'
```

### 3. 构建无签名 Release IPA

```bash
chmod +x ./build_unsigned_ipa.sh
./build_unsigned_ipa.sh
```

构建产物输出至仓库根目录的 `JMReader-unsigned.ipa`（可选传入环境变量 `MARKETING_VERSION` / `CURRENT_PROJECT_VERSION` 覆盖版本号）。仓库同时配置了 GitHub Actions（`.github/workflows/build-ios.yml`），在推送分支或 `v*` 标签时自动执行模拟器构建校验、无签名 IPA 打包，并在 `v*` 标签发布时同步生成并附带 `altstore-source.json`。

## 目录结构

```text
.
├── App/                        # 应用入口、SwiftData 容器、全局状态 AppState、Info.plist 与图标资源
├── Core/
│   ├── Network/                # 协议常量、MD5/AES-256-ECB 加解密、域名管理、API 客户端、账号 Keychain 存储
│   ├── Image/                  # 切片反混淆引擎与二级缓存图片加载器
│   └── Download/               # SwiftData 下载模型、Actor 并发下载调度、CBZ/PDF 导出器
├── Features/
│   ├── Home/                   # 首页推荐与集成搜索
│   ├── Discovery/              # 排行榜、分类浏览与随机推荐
│   ├── Search/                 # 搜索状态与过滤逻辑
│   ├── AlbumDetail/            # 作品详情、选章下载与评论区
│   ├── Reader/                 # 阅读器（条漫/翻页、缩放、偏好设置）
│   ├── Bookshelf/              # 本地收藏、下载队列与离线导出管理
│   ├── Account/                # 个人中心、云端收藏/历史与每日签到
│   ├── Settings/               # 线路测速、缓存清理、外观与 Face ID 应用锁
│   └── Shared/                 # 剪贴板识别、封面组件、设计规范与离线文件定位
├── JMReaderTests/              # 单元测试套件（8 个测试文件）
├── JMReader.xcodeproj/         # Xcode 工程配置与共享 Scheme
├── scripts/                    # LiveContainer / AltStore 软件源生成脚本（altstore-source.json）
├── build_unsigned_ipa.sh       # 无签名 Release IPA 打包脚本
└── .github/workflows/          # GitHub Actions 自动化构建与发布工作流
```

## 致谢与参考

JMReader 在协议实现、架构分层、阅读与离线导出体验上参考并致敬以下开源项目：

- **[hect0x7/JMComic-Crawler-Python](https://github.com/hect0x7/JMComic-Crawler-Python)**：移动端 API 协议常量、动态域名热更新与解密方案，以及图片四阶段切片反混淆算法的上游参考。
- **[youshen2/PicaX](https://github.com/youshen2/PicaX)**：原生 SwiftUI（`@Observable` / `NavigationStack`）工程架构、离线书架管理、坏页校验补下与 `.cbz` / `.pdf` 导出体验参考。
- **[LovelyFlash/JMComic-HarmonyOS](https://github.com/LovelyFlash/JMComic-HarmonyOS)**：移动端零第三方依赖分层规范、AES-256-ECB 解密填充兼容处理，以及模板接口签名与切片还原实现参考。
- **[BB-CHICKEN/venera-jm](https://github.com/BB-CHICKEN/venera-jm)**：加密响应数据解析与阅读器内图床分流切换体验参考。
- **[liweimin39/JmViewer](https://github.com/liweimin39/JmViewer)**：本地漫画目录组织与离线文件管理设计参考。
- **[ming-qwq520/jmcomic-flutter](https://github.com/ming-qwq520/jmcomic-flutter)**：直连移动端加密 JSON 接口、从协议层消除网页广告的纯原生客户端路线参考。

## 说明

本项目仅供个人学习 SwiftUI、Swift 6 并发与 iOS 原生开发参考。请勿用于商业用途，下载的离线内容请遵守当地法律法规与版权要求。
