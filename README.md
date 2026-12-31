# WMusic

WMusic 是面向 macOS 本地曲库的 SwiftUI 播放器。`player/` 是从开源 [Bòcan](https://github.com/bocan/bocan-music) 引入的播放器源码，使用独立的 WMusic 应用标识、数据目录和 Nocturne 配色。

## 下载

源码仓库：[williamhsu218/wmusic](https://github.com/williamhsu218/wmusic)。安装包见 [GitHub Releases](https://github.com/williamhsu218/wmusic/releases/latest)，当前版本为 **1.0.22 (26)**。

下载 `WMusic-1.0.22-macos-arm64.dmg`，打开后将 `WMusic.app` 拖入 Applications。更新前先正常退出旧应用，并保留旧应用与曲库备份；本工作区的更新继续使用下文的安装脚本维护唯一回滚。安装包不包含音乐文件、用户数据库或账号凭据，运行时无需安装 Homebrew。

从 1.0.22 起可以在应用内更新：在 WMusic 菜单选择 **Check for Updates…**，或在 About WMusic 窗口开启每天自动检查。1.0.21 及更早版本需要先手动安装一次新版。更新由 WMusic 自己的密钥签名，下载和安装前都会征求同意；工作方式与发布步骤见 [在线更新](docs/SPARKLE_UPDATES.md)。

此预编译包要求 **Apple Silicon 和 macOS 27+**。主程序的构建目标为 macOS 15，随包音频库要求 macOS 27。应用及 DMG 使用 Apple Development 个人团队签名，**尚未经过 Apple 公证**。如果 macOS 阻止首次打开，可在确认下载来源后前往“系统设置 → 隐私与安全性”查看提示。其他 Mac 的首次打开与实际播放仍需对应机器验收。附件包含 SHA-256 校验值与构建信息。版本内容见 [1.0.22 发布说明](docs/releases/v1.0.22.md)，各版本的验证范围见 [VALIDATION.md](VALIDATION.md)。

## 本地开发

开发机需要 Apple Silicon、macOS 15+、Xcode 26+、Homebrew，以及 FFmpeg、Chromaprint、TagLib、XcodeGen。依赖与首次生成步骤见 [player/DEVELOPMENT.md](player/DEVELOPMENT.md)。`player/Secrets.xcconfig` 可从同目录模板复制，空值即可编译本地播放；不要填入或提交个人 API 凭据。

```sh
./script/build_and_run.sh --verify
```

该命令构建工作区内的 WMusic 候选并启动构建产物，不安装到 `/Applications`。导入曲库时请先使用独立的测试音频目录；不要直接指向 foobar2000 的配置库或个人音乐目录做开发验收。

## 本机应用

```sh
./script/build_local_app.sh
```

正式构建需要先按 [本机稳定签名](docs/LOCAL_SIGNING.md) 配置 Apple Development 或 Developer ID 签名身份。该命令构建 Release 候选，将 TagLib、FFmpeg、`fpcalc` 及其依赖装入应用包，保留沙盒权限，并用固定身份逐层签名；证书缺失或过期时停止，不退回临时签名。候选固定为 `dist/WMusic.app`，重新构建会替换该候选，不再累积 `dist/previous/`。构建环境需要上节列出的开发依赖，运行成品无需这些 Homebrew 音频库。仅做隔离开发测试时可显式使用 `./script/build_local_app.sh --ad-hoc`，该候选不能覆盖正式安装。

正式版固定安装到 `/Applications/WMusic.app`。候选验收通过后，先正常退出 WMusic，再安装：

```sh
./script/install_local_app.sh
open /Applications/WMusic.app
```

安装脚本需要 Python 3 和当前用户对 `/Applications` 的写入权限；该位置的正式 WMusic 仍在运行时会拒绝安装，其他路径的隔离测试包不受影响。脚本核对固定身份 `com.willhsu.wmusic.local`、数字版本、Apple 签名与沙盒权限，并拒绝带调试权限的包。更新时固定签名团队与类型，双向验证新旧应用的签名要求，拒绝回退到临时签名。首次从临时签名迁入稳定签名会单独记录，原凭据仍需一次本机授权迁移。暂存应用后逐一比对所有文件的 SHA-256、目录、符号链接与可执行权限，再替换正式版并读回检查。候选与正式版完全一致时直接返回，保留原有回滚。成功安装后刷新正式应用的系统登记；应用图标变更时重启 Dock 以刷新图标缓存。脚本不会启动或强制结束 WMusic。

每次成功安装只保留一个回滚位置：`.build-logs/install-backups/current-rollback/`。其中 `WMusic.app` 是安装前的正式版，`library.sqlite` 是安装前曲库的 SQLite 在线快照，JSON 文件记录版本与完整文件校验清单。快照包含已提交的 WAL 数据并使用独立的 DELETE 日志模式，真实曲库不会被替换；首次安装没有上一个应用或曲库时会在记录中明确标注。新正式版与回滚快照全部校验通过后才淘汰旧回滚；失败时恢复旧应用，无法自动恢复时保留暂存路径并报错，处理遗留事务前不要再次安装。

需要回滚时，先正常退出 WMusic，核对回滚包和 `previous-app-files.json`，再用其中的 `WMusic.app` 替换 `/Applications/WMusic.app`。曲库快照用于另行恢复，不能在应用运行时覆盖数据库；恢复前需同时处理现存 `library.sqlite-wal` 与 `library.sqlite-shm`，避免旧 WAL 与快照混用。不要把候选、旧安装目录或其他历史备份当作正式启动入口。

已导入的单个音频文件若要修改标签，请先在应用的 Settings → Library 中用 Add Folder 选取它们所在的文件夹，再重新执行编辑。macOS 会为该文件夹授予写入权限；旧版逐文件导入时保存的权限不会自动升级。添加文件夹不会复制音频文件。主窗口左下角封面现在打开覆盖整个窗口的播放页，显示大封面和播放控制，右侧可切换实时队列与大字歌词。歌词支持逐句高亮、自动跟随和点击跳转；“播放当前曲后停止”仍可从 Playback 菜单使用。播放页展开时隐藏曲库导航和搜索工具栏，收起后恢复原来的导航、选择与搜索状态。

曲库搜索支持中文名称的部分匹配和拼音：输入“杰伦”能找到“周杰伦”，输入拼音全拼（qingtian）、首字母（zjl）或混合写法（zhoujl）也能找到对应的歌曲、歌手和专辑；英文与全文搜索的结果仍排在前面。按歌名、歌手、专辑、流派或作曲者排序时，中文名按拼音首字母归入 A 到 Z，与英文名混排（“阿杜”与 Adele 同在 A），同一字母内按拼音排序。拼音读音来自 macOS 自带的转换，少数多音字可能按系统读音归类。

旧版 Windows 标签软件常把中文按 GBK 写进声明为 Latin-1 的标签，导入后显示成“ÖÜ½ÜÂ×”这类带重音的拉丁字母。WMusic 读取标签时会识别并还原为中文（例如“周杰伦”），只在全部字符都能组成 GB2312 汉字时才改动，Björk、Sigur Rós 等欧洲文字保持原样。已导入的乱码歌曲可用 Tools → **Repair Garbled Chinese Tags** 一次修复：只重新读取这些歌曲，播放次数、评分和播放列表保留，空出来的乱码歌手与专辑会被清理；音频文件本身不改写。离线 NAS 上的歌曲读不到时会计入失败数，重新连接后再运行即可。

在线歌词默认关闭，可在 Settings → Lyrics 的 **Online lyrics (opt-in)** 中开启：**Fetch missing lyrics online** 使用 LRClib，**Use NetEase Cloud Music as a fallback** 与 **Use Kugou as a fallback** 为备用渠道。已开启的渠道依次尝试 LRClib、网易云音乐、酷狗，只发送歌名、歌手等匹配信息，不需要账号；本地歌词文件、手动编辑和已内嵌的同步歌词保持原有优先级。

歌词带有翻译时（网易云音乐、酷狗的双语歌词，或同一时间戳写两行的本地 LRC），每一句下方显示翻译，可在 Settings → Lyrics 的 **Show translations under lyrics** 关闭。酷狗歌词优先获取逐字时间轴，本地增强 LRC（`<mm:ss.xx>` 逐字标记）同样支持；当前句会随演唱逐字点亮。保存歌词时逐字时间轴与翻译一并保留。在 View 菜单选择 **Show Desktop Lyrics**，或在歌词设置中打开 **Show desktop lyrics**，即可显示桌面歌词：浮在其他窗口之上、所有桌面可见，显示当前句及翻译或下一句；拖动文字可移动位置，鼠标移上去时可点关闭按钮隐藏。关闭主窗口后桌面歌词仍会跟随播放。网易云音乐的公开接口不提供逐字时间轴，因此来自网易云的歌词仍按整句高亮。

目前验收的是本机 Apple Silicon 环境；其他 Mac 的系统兼容性和首次打开流程仍需在对应机器上验证。当前个人团队签名包尚未经过 Apple 公证。

## NAS 曲库

在 Settings → Sources 中选择 **NAS / Tailscale (SMB)**，即可接入群晖等 NAS 的 SMB 音乐共享。**Music Servers → Add Server** 也可选择这个入口：

1. 输入 NAS 的 Tailscale IP、MagicDNS 设备名或局域网地址，也可以填写 `smb://nas.example` 或 `smb://nas.example/music`（此处是占位示例，请换成自己的地址）。共享目录可选：既可直接填服务器地址、连接后选择共享，也可填写完整共享路径。若粘贴 `nas.example:5001` 或 `https://nas.example:5001` 这样的群晖 DSM 网页地址，WMusic 会显示实际 SMB 连接目标，使用标准 SMB 端口 445；显式填写 `smb://` 时保留自定义端口。点击 **Connect in Finder…**，在 macOS 窗口中选择共享并登录。使用 Tailscale 时，当前 Mac 和 NAS 需连接同一 tailnet，NAS 需启用 SMB 并允许该连接。WMusic 不保存 NAS 账户密码；是否记住登录由 macOS 钥匙串处理。
2. 完成连接后回到 Sources，点击 **Choose NAS Folder…**，选取已挂载共享中的音乐文件夹，授予 WMusic 持续访问权限。已在 Finder 连接的共享可以直接选择文件夹。
3. 导入的 NAS 文件夹会出现在侧栏 Sources 中，点击即可浏览该文件夹的歌曲；歌曲也会并入现有曲库。WMusic 直接读取共享文件，不复制音频到 Mac。

NAS 断开或目录读取失败时，扫描保留已导入歌曲，不将临时断线当作文件删除。Sources 显示上次扫描的可用状态；使用 **Reconnect…** 重新连接后点击 **Rescan**。服务器上的新增或修改文件可能需要手动扫描才能更新。若 macOS 把同一个共享挂载到不同路径（例如 `Music` 变成 `Music-1`），下次扫描会核对 SMB 服务器与共享名，确认是同一个共享后自动把来源和其中歌曲移到新路径，播放次数、评分、播放列表、队列和播放历史都保留；服务器或共享名不同，或新路径已被其他来源占用时，仍按原挂载路径处理，不导入重复歌曲。

启动时只从曲库恢复队列、当前曲目和续播位置，不读取音频文件，因此 NAS 休眠或外接磁盘暂不可用不会导致恢复失败；点击播放时才加载，加载失败后可再次点击重试。退出时先保存位置与队列，最多等待 3 秒，卡住的网络卷不会阻止退出、注销或重启。

Sources 的 **Music Servers** 仍支持 Subsonic/OpenSubsonic 兼容音乐服务，例如 NAS 上的 Navidrome；填写服务的 HTTP(S) 地址和账户信息即可浏览、串流其曲库。群晖 DSM 网页地址和 `smb://` 共享地址分别使用各自入口。本轮新增连接流程针对 SMB；其他已挂载的文件共享仍可通过 Settings → Library → Add Folder 添加。

通过 Tailscale 连接 Navidrome 时，在 **Music Servers** 填写音乐服务本身的 HTTP(S) 地址与端口，使用 Navidrome 账号；DSM 网页管理地址和 SMB 共享地址仍使用各自入口。应用为 Tailscale 地址与 MagicDNS 配置了 HTTP 连接例外，公网连接继续遵循 ATS 策略。

旧的 ad-hoc 构建会随重建改变身份，造成保存的钥匙串授权失效；普通自签证书也不能解决隐藏分区仍按构建摘要识别的问题。新的正式构建流程固定 Apple 签名团队与类型，并检查更新连续性。初次迁移、切换账户或系统安全策略要求重新认证时，来源页仍提供 **Unlock Saved Credential…**。后台检查不会持续弹出钥匙串密码窗口。已成功读取的凭据只在本次进程内缓存，持久保存仍使用 macOS 钥匙串。

**Music Servers → Songs** 首次读取整个曲库并保存固定列表。切换页面或重启后沿用已保存列表；只有手动刷新才检查音乐变化。刷新完整成功后才更新列表，保留原有歌曲顺序并追加新歌曲；读取失败时继续保留原列表。**Random** 使用独立的随机列表。点击列标题进行排序后，双击或右键播放会从所选歌曲开始，按当前显示顺序建立队列；排序在切页和重启后保留，播放高亮不会自动滚动列表。

## 目录

- `player/`：播放器源码与其原始 Apache-2.0 许可、第三方声明；[来源与本地改动](player/UPSTREAM.md)。
- `script/build_and_run.sh`：构建并运行工作区开发版本。
- `script/build_local_app.sh`：使用固定签名身份构建独立的本机应用。
- `script/signing_policy.py`：配置签名身份、检查证书和更新身份连续性；不保存私钥。
- `script/install_local_app.sh`：固定安装正式版并维护唯一应用与曲库回滚快照。
- `script/package_dmg.py`：把验收过的候选打包为 DMG。
- `script/make_appcast.py`：生成并签名应用内更新使用的 `appcast.xml`。
- `script/check_publish_privacy.py`：检查源码、文档与 Git 历史中的网络地址。
- `dist/`：本机构建候选的输出目录。
- `.build-logs/`：构建日志、验收证据与 `install-backups/current-rollback/` 唯一回滚快照。
- `docs/releases/`：本地发布说明。下载与版本列表见 [GitHub Releases](https://github.com/williamhsu218/wmusic/releases)。
- [本地候选验收记录](VALIDATION.md)：构建、运行、合成音频播放和仍待确认的能力。
