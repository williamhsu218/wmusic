# 本机稳定签名

服务器凭据保存在登录钥匙串中。临时签名的身份与单个构建绑定；即使路径和 Bundle ID 相同，重新构建后也会改变。普通自签证书不能单独解决钥匙串分区仍按 cdhash 识别的问题。

本机可使用 Xcode Personal Team 提供的 Apple Development 证书；对外分发使用 Developer ID。两者是不同签名渠道，不能在更新时混用。免费个人团队的签发资格、证书有效期和配置限制以 Apple 与 Xcode 的实际结果为准，不承诺证书永久有效，也不把开发签名等同于公证分发。

## 首次配置

1. 在 Xcode → Settings → Apple Accounts 登录自己的账户，选择 Personal Team，创建 Apple Development 证书。账户、双重验证、协议和私钥授权均在本机完成；不要把私钥、账户密码或验证码发到聊天或提交进仓库。
2. 通过 `security find-identity -v -p codesigning` 查看有效签名身份。选择属于自己的证书 SHA-1 指纹，不使用其他组织的证书。
3. 执行 `python3 script/signing_policy.py configure --identity CERTIFICATE_SHA1`。工具只对隔离的小程序进行签名验证，确认 Apple 证书链、Mac 签名用途与团队身份，再保存公开配置到 `~/Library/Application Support/WMusicBuild/signing.json`。私钥仍在钥匙串。
4. 执行 `./script/build_local_app.sh`。中间构建仍可临时签名，最终候选连同嵌入库和辅助程序使用配置的稳定身份签名，保留沙盒且不带调试权限。
5. 在独立 QA 沙盒验收候选。正式应用正常退出后通过 `./script/install_local_app.sh` 安装，保留唯一回滚及 SQLite 快照。
6. 旧临时签名条目需要一次本机授权迁移。验证新签名要求与团队分区后，正常退出并重启应用，测试实际服务器连接。没有这一步不得声称迁移验收通过。

## 后续更新

常规构建读取相同的本机配置。证书或私钥缺失、失效时构建会在覆盖候选前停止，不会自动降级到临时签名。续期后重新运行 configure 选择新指纹；团队与签名类型必须与原配置一致。

最终应用的签名要求绑定 Apple 证书链、Mac 证书用途、个人团队和 Bundle ID，不绑定单次构建的 cdhash 或某张证书的名称。钥匙串同时保留对应团队分区与应用访问规则，因此普通更新可以沿用授权；更换团队、签名渠道或重置钥匙串需要另行处理。

安装前要求候选匹配配置，并用新旧应用的实际 designated requirement 相互验证。团队、签名渠道或识别条件改变时拒绝覆盖正式应用。旧版仍为临时签名时，首次迁入稳定签名会记录为明确的迁移；候选与正式版完全相同时保留现状和回滚。

`./script/build_local_app.sh --ad-hoc` 仅供隔离开发候选。安装脚本不会让这样的新候选覆盖正式版。不要修改 Bundle ID、删除真实凭据、给所有应用放开钥匙串，或关闭沙盒来绕开授权问题。

## 个人团队 DMG

已验收的 `dist/WMusic.app` 可用 `script/package_dmg.py` 打包。用安装了 `ds_store==1.3.3` 的 Python 环境运行该脚本；它检查固定签名身份，将应用、Applications 链接及双语安装说明装入压缩只读 DMG，并用相同个人团队身份签名。输出已存在时拒绝覆盖。该流程不修改源应用或用户数据，也不执行公证。

发布前检查挂载界面、包内应用完整文件清单、签名、实际最低系统要求与隐私；附上 SHA-256 和构建信息。上传后重新下载、校验并挂载附件。个人团队包首次打开可能需要接收者在系统设置中自行确认，发布说明必须明确尚未公证。

## 验收标准

- 两个代码内容不同、签名身份相同的构建具有不同 cdhash，但签名要求相互兼容。
- 构建 A 在隔离命名空间写入合成凭据，退出后由构建 B 在禁止交互的条件下读取成功。仅显示相同证书名称不算验证。
- 正式应用安装后完成一次授权迁移，之后冷启动真实连接成功；曲库、队列、历史和唯一回滚保持完整。
- 运行 `python3 script/test_signing_policy.py` 验证拒绝降级、团队/渠道变化、实际临时签名差异和安装快照行为。

依据：[Apple 签名要求](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements)、[Personal Team](https://developer.apple.com/help/account/basics/about-your-developer-account)、[钥匙串分区身份实现](https://github.com/apple-oss-distributions/Security/blob/main/securityd/src/clientid.cpp)。
