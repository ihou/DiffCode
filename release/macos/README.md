# 官网下载版发布（Developer ID + Sparkle + Cloudflare R2）

两条线分开：

| 命令 | 做什么 | 产物（`dist/macos/`） |
| --- | --- | --- |
| `./build_macos.sh` | 构建、Developer ID 签名（由内向外，不用 `--deep`）、Hardened Runtime、公证并装订；再打 root-based `.pkg`，同样签名公证 | `DiffCode.app`、`DiffCode.app.zip`、`DiffCode-<版本>.pkg`、`SHA256SUMS.txt` |
| `./upgrade_macos.sh` | （默认先重新构建）用 Sparkle 私钥签 `.app.zip`，生成 `appcast.xml`，上传到 R2，再从公网下载回来校验 | 远端 `diffcode/macos/stable/appcast.xml` 和 `DiffCode-<版本>-<build>.app.zip` |

## 第一次使用

1. `release/macos/.macos.env`：从 `.macos.env.example` 复制，填团队、公证 API Key、R2 桶和 access key（同一个桶可以放几个应用，各用各的 `R2_PREFIX` 目录）。文件被 git 忽略，权限建议 600。
2. `release/macos/AppInfo.local.env`：从 `AppInfo.local.env.example` 复制，填 Sparkle 的 `SUFeedURL` 和 `SUPublicEDKey`，构建时写进 Info.plist。EdDSA 私钥放在登录钥匙串里（Sparkle 的 `generate_keys` 生成，钥匙串条目名为 `https://sparkle-project.org`）。第一次签名时 macOS 会弹窗问是否允许 `sign_update` 读取钥匙串，点「始终允许」。
3. 公证 Key：`NOTARY_KEY_PATH` 是相对路径时按 `.macos.env` 所在目录解析；`.p8` 放在仓库外时，用 `SHARED_NOTARY_KEY_PATH` 写它的绝对路径。不要把 `.p8` 复制进仓库。

## 发一个新版本

1. 改 `release/version.env`：`MARKETING_VERSION` 和 `BUILD_NUMBER` 都要比线上大（脚本会下载线上 appcast 比较，不大就失败；紧急情况 `SKIP_REMOTE_VERSION_CHECK=1`）。
2. 可选：写更新说明 `release/macos/release-notes/<版本>.html`，用 `RELEASE_NOTES_FILE=…` 传入。
3. `DRY_RUN=1 ./upgrade_macos.sh` 先看一遍签名和 appcast；没问题再 `./upgrade_macos.sh`。
4. 首次下载的用户用 `DiffCode-<版本>.pkg`（或 `DiffCode.app.zip`）；装好后的版本会自己从 appcast 更新。
5. GitHub Release 发布后，等 `windows.yml` 和 `linux.yml` 把 Windows、Linux 的文件附上去，再运行 `release/publish_downloads_r2.sh <版本>`（可以先加 `DRY_RUN=1`）：把这些安装包校验后放一份到 R2 的 `diffcode/releases/<版本>/`，最后更新 `diffcode/releases/latest.json`。Windows 和 Linux 版检查更新先读它、从这里下载，读不到才问 GitHub（有的网络连不上 GitHub）。

线上 appcast：<https://r2-public.nanshanbei.com/diffcode/macos/stable/appcast.xml>（0.1.0 (1) 于 2026-11-13 发布；0.2.0 (2) 于 2026-11-14 发布；0.3.0 (3) 于 2026-11-14 发布；0.3.1 (4) 于 2026-11-15 发布；0.3.2 (5) 于 2026-11-16 发布，Intel 版从这一版开始（更新源 `diffcode/macos/stable-intel/appcast.xml`）；0.4.0 (7) 于 2026-11-17 发布；0.4.1 (8) 于 2026-11-18 发布；0.4.2 (9) 于 2026-11-18 发布；0.4.3 (10) 于 2026-11-18 发布；0.4.4 (11) 于 2026-11-20 发布；0.4.5 (12) 于 2026-11-22 发布；0.4.6 (13) 于 2026-11-27 发布；0.4.7 (14) 于 2026-11-27 发布；0.4.8 (15) 和 0.4.9 (16) 都于 2026-11-28 只上传到 GitHub Release，没有推送 Sparkle 更新（这两版是 Linux 版的新增和修复，Mac 版没有改动）；0.5.0 (17) 于 2026-11-29 发布；0.6.0 (18)、0.6.1 (19)、0.7.0 (20)、0.7.1 (21) 和 0.7.2 (22) 都于 2026-12-01 发布；0.7.3 (23)、0.7.4 (24)、0.7.5 (25) 和 0.7.6 (26) 都于 2026-12-02 发布；0.7.7 (27)、0.8.0 (28) 和 0.8.1 (29) 都于 2026-12-03 发布；0.8.2 (30)、0.8.3 (31)、0.9.0 (32)、0.10.0 (33)、0.10.1 (34)、0.10.2 (35) 和 0.11.0 (36) 都于 2026-12-04 发布；0.11.1 (37)、0.12.0 (38)、0.12.1 (39)、0.13.0 (40) 和 0.14.0 (41) 都于 2026-12-05 发布；0.15.0 (42)、0.15.1 (43)、0.16.0 (44)、0.17.0 (45) 和 0.17.1 (46) 都于 2026-12-06 发布；0.17.2 (47)、0.17.3 (48)、0.17.4 (49)、0.17.5 (50)、0.17.6 (51)、0.17.7 (52) 和 0.18.0 (53) 都于 2026-12-07 发布；0.18.1 (54)、0.19.0 (55)、0.20.0 (56)、0.20.1 (57)、0.21.0 (58)、0.21.1 (59)、0.22.0 (60)、0.22.1 (61) 和 0.22.2 (62) 都于 2026-12-08 发布；0.22.3 (63)、0.23.0 (64)、0.24.0 (65)、0.25.0 (66)、0.26.0 (67)、0.27.0 (68) 和 0.28.0 (69) 都于 2026-12-09 发布；0.28.1 (70)、0.28.2 (71)、0.29.0 (72) 和 0.29.1 (73)、0.30.0 (74)、0.31.0 (75)、0.32.0 (76)、0.32.1 (77)、0.32.2 (78) 都于 2026-12-10 发布；0.33.0 (79)、0.33.1 (80) 和 0.34.0 (81) 都于 2026-12-11 发布；0.35.0 (82)、0.35.1 (83)、0.35.2 (84) 和 0.36.0 (85) 都于 2026-12-14 发布；0.36.1 (86)、0.37.0 (87)、0.38.0 (88) 和 0.38.1 (89) 都于 2026-12-15 发布；0.38.2 (90)、0.39.0 (91) 和 0.39.1 (92) 都于 2026-12-16 发布；0.40.0 (93) 于 2026-12-17 发布；0.40.1 (94) 同日只上传到 GitHub Release，没有推送 Sparkle 更新（Windows 终端图标的修复，Mac 版没有改动）；0.41.0 (95) 同日发布；0.42.0 (96) 2026-12-18 发布；0.42.1 (97) 同日发布；0.43.0 (98) 同日发布；0.44.0 (99) 同日发布；0.44.1 (100) 同日发布；0.44.2 (101) 同日发布；0.45.0 (102) 同日发布；0.46.0 (103) 于 2026-12-19 发布；0.47.0 (104) 同日发布；0.48.0 (105) 于 2026-12-20 发布；0.49.0 (106) 同日发布；0.50.0 (107) 于 2026-12-21 发布；0.50.1 (108) 同日只上传到 GitHub Release，没有推送 Sparkle 更新（Windows 终端卡死的修复，Mac 版没有改动）；0.51.0 (109) 同日发布；0.52.0 (110)、0.53.0 (111)、0.54.0 (112)、0.54.1 (113)、0.55.0 (114)、0.56.0 (115) 和 0.56.1 (116) 都于 2026-12-22 发布，0.56.2 (117) 于 2026-12-23 发布；0.57.0 (118) 同日发布；0.60.0 (121) 于 2026-12-24 发布；0.61.0 (122)、0.62.0 (123)、0.63.0 (124) 同日发布；0.64.0 (125)、0.65.0 (126)、0.66.0 (127) 于 2026-12-25 发布；0.67.0 (128)、0.68.0 (129)、0.68.1 (130)、0.69.0 (131) 于 2026-12-26 发布，0.70.0 (132)、0.71.0 (133)、0.72.0 (134) 于 2026-12-27 发布；0.73.0 (135) 于 2026-12-28 发布；0.73.1 (136) 同日只上传到 GitHub Release，没有推送 Sparkle 更新（Windows 菜单的修复，Mac 版没有改动）；0.74.0 (137) 同日发布；0.75.0 (138) 于 2026-12-29 发布；0.76.0 (139)、0.77.0 (140) 同日发布；0.78.0 (141) 于 2026-12-30 发布；0.79.0 (142) 于 2026-12-30 发布；0.80.0 (143) 于 2026-12-31 发布；0.81.0 (144) 于 2026-12-31 发布；0.82.0 (145) 于 2027-01-01 发布；当前是 0.83.0 (146)，更新说明见 `release-notes/0.83.0.html`；GitHub Release 上传同一份 zip 和 pkg，固定文件名 `DiffCode.zip` / `DiffCode.pkg`，Intel 版是 `DiffCode-Intel.zip` / `DiffCode-Intel.pkg`，Windows 的安装包、zip 和 `SHA256SUMS-windows.txt` 由 `.github/workflows/windows.yml`、Linux 的两个 tar.gz 和 `SHA256SUMS-linux.txt` 由 `.github/workflows/linux.yml` 在发布后自动附加，见 `windows/PORTING.md`）。

## Intel 版

Apple Silicon 版只含 arm64，Intel Mac 打不开。Intel 版单独构建、单独发布，Apple Silicon 版不因此变大：

1. `ARCH=x86_64 ./build_macos.sh`：产物在 `dist/macos-intel/`，同样签名、公证、装订。
2. `DRY_RUN=1 ARCH=x86_64 ./upgrade_macos.sh`，没问题再 `ARCH=x86_64 ./upgrade_macos.sh`：发布到 Intel 自己的更新源，R2 前缀是 `R2_PREFIX` 后面加 `-intel`（线上是 `diffcode/macos/stable-intel/appcast.xml`），Intel 版应用的 `SUFeedURL` 指向这里。规则见 `release/macos/scripts/arch_lane.sh`。
3. GitHub Release 上的文件名固定为 `DiffCode-Intel.pkg` / `DiffCode-Intel.zip`，校验和与 Apple Silicon 版的写在同一个 `SHA256SUMS.txt` 里。

## 脚本会拦下的问题

- 应用里没有 `SUFeedURL` / `SUPublicEDKey`（发出去就再也收不到更新），或 `SUFeedURL` 和这次要发布的 appcast 地址不一致。
- `R2_PREFIX` 为空：appcast 会落到桶的根目录，桶里放着别的应用时可能覆盖它们的文件。
- Sparkle 签名和应用内置的 `SUPublicEDKey` 不是一对（`verify_ed_signature.swift` 独立校验，`sign_update --verify` 发现不了这种情况）。
- 应用没公证、没装订，或 zip 里的不是 `dist/macos` 里这个版本。
- 构建出的架构不对（`lipo -archs`），或要把一种架构的应用发到另一种架构的更新源：Intel 用户会被「更新」成打不开的版本，反过来也一样。
- 链接了 Homebrew 的动态库、带 `get-task-allow`、`Installer.xpc` 被沙盒化、嵌套组件不是本团队签名。
- 上传后公网 appcast 指向的文件不对、长度不符、签名校验失败。

App Store 版不走这里，见 `release/appstore/`。
