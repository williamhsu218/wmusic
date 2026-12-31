# 在线更新

WMusic 从 1.0.22 起使用 [Sparkle](https://sparkle-project.org) 在应用内更新。1.0.21 及更早版本没有这个功能，需要手动安装一次新版。

## 工作方式

- 更新源是最新 GitHub Release 的附件 `appcast.xml`，地址固定为 `https://github.com/williamhsu218/wmusic/releases/latest/download/appcast.xml`。发布一个带该附件的正式 Release 就是推送更新；草稿和预发布版本不会被推送。
- 更新源和 DMG 都用 WMusic 自己的 EdDSA 密钥签名，应用用 `Info.plist` 中的 `SUPublicEDKey` 验证。签名不符、应用标识不符或安装包形式的更新都会被拒绝。
- 第二次启动时询问是否自动检查，之后每天最多一次。每次下载和安装都需要用户确认，不会静默安装。检查时只向 GitHub 请求更新源，不发送系统信息。
- Debug 构建和 E2E 运行不启动更新。不得改用上游 Bòcan 的更新源或密钥。

应用保留沙盒，因此需要 `SUEnableInstallerLauncherService` 和 `Bocan.entitlements` 中的两个 `mach-lookup` 例外（`-spks`、`-spki`）。`player/Scripts/embed-deps.sh` 展开其中的应用标识，并逐层签名 Sparkle 的组件；`script/build_local_app.sh` 会检查两者是否齐全。

## 签名私钥

私钥只保存在发布用 Mac 的登录钥匙串中：服务名 `https://sparkle-project.org`，账户 `com.willhsu.wmusic.local`。不要提交、上传或发到聊天。

**请另外保存一份离线备份。** 私钥丢失后，已安装的 WMusic 无法再收到更新，所有人都得重新手动安装。备份时在终端执行下面的命令，把生成的文件存入密码管理器或加密磁盘后删除原文件：

```sh
player/DerivedData/SourcePackages/artifacts/sparkle/Sparkle/bin/generate_keys --account com.willhsu.wmusic.local -x wmusic-update-key
```

## 发布一个更新

1. 提高 `player/Resources/Info.plist` 的版本号和 `player/project.yml` 的 `CURRENT_PROJECT_VERSION`。Sparkle 按构建号比较新旧，构建号必须递增。
2. 写好 `docs/releases/v<版本>.md`。`## 安装` 之前的内容会显示在更新窗口中。
3. 执行 `./script/build_local_app.sh` 并验收候选，再用 `script/package_dmg.py` 打包。
4. 执行 `python3 script/make_appcast.py dist/WMusic-<版本>-macos-arm64.dmg`。它从 DMG 内的应用读取版本与最低系统，用钥匙串中的私钥签名，再用应用内的公钥核对，生成 `dist/appcast.xml`。钥匙串首次询问时由本人允许。
5. 创建 GitHub Release，把 DMG、`appcast.xml`、校验值和构建信息一起上传。先建草稿，附件齐全后再公开，避免更新源短暂缺失。
6. 公开后下载更新源地址，确认与本地文件一致，再从上一个版本实际检查一次更新。

`appcast.xml` 签名后不能再改动，哪怕一个空格；需要修改时删除后重新生成。

## 本机正式版

应用内更新直接替换 `/Applications/WMusic.app`，**不会**更新 `.build-logs/install-backups/current-rollback/`，也不会备份曲库。需要保留回滚时，本机继续使用 `script/install_local_app.sh` 安装。
