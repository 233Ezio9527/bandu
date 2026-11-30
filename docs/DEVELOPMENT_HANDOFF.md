# 伴读：两台 Windows 电脑开发交接

更新日期：2026-11-30。本文记录当前源码的可移植交接信息；项目根目录是当前开发源码，目录名中的 `v058` 不代表当前应用版本。先阅读根目录 `AGENTS.md`，再继续开发。

**U 盘补齐资源：** 用户已决定 `assets/fonts/BanduReportSC-Regular.ttf` 和 `third_party/pdfrx/assets/pdfium.wasm` 不上传 GitHub，改用 U 盘携带。克隆仓库后先按 [USB_ASSETS.md](USB_ASSETS.md) 放回原路径并校验，再构建。除这两个明确排除的文件外，本地路径依赖仍随仓库同步；不要用 `git add -f` 将它们重新加入历史。

## 开发范围与当前状态

- 仅开发、构建、打包和提供 **Windows x64** 版本。用户已取消安卓版，不安排 Android 构建、验证或交付。
- 页面、真实拖放、桌面兼容性和设备体验由用户集中验收。代理可继续代码修改、非 UI 数据测试、静态检查与普通 Windows 构建；不要自行启动应用或运行页面／原生 UI／性能测试。
- 当前应用版本为 **0.70.0+70**，数据库 schema **32**。小说详情下方提供带原文出处的人物与事件关系图，按已读范围生成及更新。
- 普通 `lib/main.dart` Windows Release 已构建，候选包已提供。候选包不代表正式交付：`delivered`、`published`、`completeV1` 均为 `false`。
- 待完成：用户页面与真实拖放验收、Windows 普通版本可用性与兼容性验收、启动／前台／输入延迟与完整应用内存性能验收，以及最终 Windows 需求核对。当前没有新的整套回归结果，也没有本版 UI 执行或内存实测结果。

以上状态摘自原工作目录 `CURRENT_STAGE.json` 的 **`development`**，不是其顶层历史交付状态。家里无需恢复原工作目录中的历史应用副本；以本仓库源码和后续提交为准。继续开发后同步更新本文的状态摘要。

本版已有记录：60 项非 UI 测试通过，静态分析及普通 Windows Release 构建通过。构建与压缩包校验记录位于开发机 `artifacts/reading-graph-v070/`。页面体验由用户集中验收。

已知限制：图谱提取缓存保存在本机当前书库，恢复便携备份后可重新生成；书架布局、层名、系列和书脊图片仍是本机书库数据，未纳入便携备份；自绘最大化按钮不提供 Windows 11 悬停分屏菜单。

## 家里电脑的环境

| 项目 | 要求 |
| --- | --- |
| 系统与终端 | Windows x64、PowerShell |
| 版本管理 | Git；使用自己的 GitHub 账号访问该私有仓库 |
| Flutter / Dart | `pubspec.yaml` 要求 Flutter `>=3.47.0`、Dart `^3.13.0` |
| 本机已用 SDK | Flutter **3.47.7 stable**，Dart **3.13.5**；Flutter revision `abaf9c523780a608bd46686fd5e53740a07077f8`。新电脑优先使用相同版本 |
| Windows 原生工具 | Visual Studio 2022 Build Tools 的 C++ 桌面构建工具、MSVC x64/x86、CMake 与 Windows SDK；现有安装脚本指定 Windows 11 SDK 26100 |

Flutter SDK 自带 Dart。SDK、构建工具和包缓存各自在电脑上安装，不放入源码仓库。此项目只做 Windows，无需为本任务安装 Android 工具链。

保留并同步 `pubspec.lock`；首次配置使用 `pub get`，不要为换电脑直接执行依赖升级。`pubspec.yaml` 使用两个本地路径依赖，以下目录必须完整保留，不能仅复制 `lib/`：

- `third_party/pdfrx/`
- `third_party/pdfrx_engine/`

源码、测试、`windows/`、`scripts/`、`assets/`、`third_party/`、文档和依赖声明应随仓库同步。`build/`、`.dart_tool/`、Windows `ephemeral/`、包缓存和安装包由各台电脑生成。阅读书库、个人设置与接口配置不属于代码同步内容。

## 首次克隆与脚本适配

1. 从 GitHub 私有仓库复制实际克隆地址，在家里选择一个较短的英文目录克隆并用 Codex 打开。无需使用公司电脑的用户名或项目绝对路径。
2. 安装上述 SDK 和 Windows 构建工具。检查 `flutter --version`、`flutter doctor -v` 的 Windows 工具链结果；不运行应用。
3. **先处理以下脚本路径，再运行准备／构建脚本。** 当前脚本尚未完成跨机器参数化，仅克隆源码不等于环境已经就绪。

| 文件 | 当前约束与处理方法 |
| --- | --- |
| `scripts/env.ps1` | Flutter 路径可通过 `FLUTTER_ROOT` 指定；默认是 `D:\codex-toolchains\flutter`。`PUB_CACHE`、临时目录等仍写死在 `D:\codex-toolchains`，且会覆盖已有环境变量。若家里没有相同目录，需先把这些值改为适合本机的路径，或统一改成可配置值后提交供两边共用 |
| `scripts/install-windows-build-tools.ps1` | 安装位置固定在 `D:\codex-toolchains\vs-build-tools`；它是一次性安装工具，不要在已有环境上重复运行。使用其他安装位置时需同时适配打包脚本 |
| `scripts/package-prototype.ps1` | 打包时从上述固定 Build Tools 目录寻找 VC 运行库。实际安装在其他位置时，必须调整运行库查找路径；默认只打包 Windows，不传 `-IncludeAndroid` |
| `scripts/prepare-windows.ps1` | 使用 `pub get --offline`；首次克隆时依赖缓存为空，需要先联网填充同一个 `PUB_CACHE`，不能直接期待离线准备成功 |
| `scripts/windows-task.ps1` | 使用目录联接和临时盘符处理原生构建路径，需要 R 至 X 中有可用盘符。不要复制公司电脑的 CMake 缓存、目录联接或已生成构建目录 |

路径配置正确后，在项目根目录执行首次依赖准备；这只下载依赖与 Windows 构建资源，不启动应用：

```powershell
. .\scripts\env.ps1
& $flutterCommand --no-version-check precache --windows
& $flutterCommand --no-version-check pub get
```

随后可按任务需要执行普通 Windows 构建：

```powershell
& .\scripts\windows-task.ps1 -Task build
```

该任务默认入口为 `lib/main.dart`，普通发布文件位于 `build/windows/x64/runner/Release/`。打包使用 `scripts/package-prototype.ps1`，生成物在 `dist/`。根目录 `AGENTS.md` 中的公司交付目录是原电脑的存放约定；家里不要把不存在的公司用户目录当成源码目录，生成物先保留在本机项目 `dist/`。

不要为确认环境而调用 `run`、`integration`、`benchmark` 或内存测试任务。`-Task check` 会执行完整 Flutter 测试集合，不是单纯静态检查；当前代理只能按修改范围选择已确认的非 UI 测试，避免把它当成默认验收命令。

## 每次换电脑的同步流程

两台电脑各保留自己的克隆，使用同一个远端仓库。尽量每次只在一台电脑上修改同一条开发分支。

开始工作前，在项目目录执行：

```powershell
git status
git pull --ff-only
```

先确认没有上次遗留的未提交修改；如果拉取失败或分支已经分叉，保留两边修改，处理完合并／变基后再继续，不使用强制推送覆盖另一台电脑。

结束工作、准备换电脑前：

```powershell
git status
git diff
git add -A
git diff --cached --stat
git diff --cached
git commit -m "说明这次完成的修改"
git push
```

提交前检查暂存内容只含本次需要同步的源码、资源和文档。把完成事项、实际检查结果、待用户验收事项同步写入本文或对应交接文档；推送成功后，另一台电脑拉取即可继续。未提交或未推送的改动不会自动到另一台电脑，Codex 对话也不能代替 Git 同步。
