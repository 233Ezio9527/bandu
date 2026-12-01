# 伴读

**[下载 Windows x64 压缩包（v0.70.0 预发布版）](https://github.com/233Ezio9527/bandu/releases/download/v0.70.0/bandu-prototype-0.70.0-windows-x64.zip)**

将压缩包完整解压，再双击解压目录中的 `bandu_reader.exe` 启动伴读。

伴读是一款使用 OpenAI Codex 开发的 Windows x64 本地阅读器，支持电子书、PDF 和漫画。阅读进度、划线和笔记保存在本机。读小说时，可以选中一段原文向模型提问，也可以按已读进度整理人物与事件，再从图谱回看对应的原句。

## 导入与阅读

在书架选择 **导入书籍**，或将文件拖入书架。书多时可以用列表查找书名，也可以在拟真书架里按层和系列摆放。

| 内容 | 支持格式 | 阅读方式 |
| --- | --- | --- |
| 电子书 | TXT、Markdown（.md）、EPUB | 按目录跳转，调整字号和排版，选取原文做划线或笔记。 |
| PDF | PDF | 按原页阅读并添加页书签。有可提取文字层的页面支持选文。 |
| 漫画 | CBZ、含图片的 ZIP、图片文件夹 | 按图像翻页并保存阅读位置。散图可通过 **导入图片文件夹** 加入书架。 |

## AI 伴读

本地阅读无需配置模型。要使用伴读，在 **设置 → 接口与用量 → API 池** 中添加兼容 OpenAI Chat Completions 的接口、模型和密钥。发起请求时，伴读会将该任务所用的原文片段发送至所选接口。

- **原文讨论**　选中一段文字获取解释，再围绕同一段追问。阅读时记下的想法可以收进灵感库，按书籍或标签查找。
- **人物与事件**　从书架打开小说详情，在 **人物与事件** 中选择 **生成关系图**。图谱仅分析当前位置之前实际读过的文字。主角尚未明确时会标出暂定中心，点击人物、事件或关系可查看原文依据，也可以按已证实的别称查找人物。
- **增量更新**　继续阅读后，选择 **更新关系图** 补充新内容。中途停止会保留已完成的分段，再次查看已有图谱无需调用模型。

## 书库与备份

在 **设置 → 书库数据 → 存储与备份** 中创建或恢复便携备份，迁移原文和阅读记录。拟真书架的摆放位置、层名、系列及书脊图片保存在当前设备。图谱缓存也保存在本机，恢复备份后可根据已读记录重新生成。

## 从源码构建

项目使用 Flutter、Dart 和 SQLite。构建目标为 Windows x64，已验证的工具链为 Flutter 3.47.7、Dart 3.13.5 和 Visual Studio 2022 的 C++ 桌面构建工具。

首次克隆后，先校验本地提供的中文字体和 PDF 引擎资源，再按本机安装位置配置 PowerShell 脚本中的工具链和缓存路径。[资源清单与校验方法](docs/USB_ASSETS.md) · [Windows 开发环境配置](docs/DEVELOPMENT_HANDOFF.md)

以下命令在仓库根目录执行。

```powershell
. .\scripts\env.ps1
& $flutterCommand --no-version-check precache --windows
& $flutterCommand --no-version-check pub get
.\scripts\windows-task.ps1 -Task build
```

构建结果位于 `build/windows/x64/runner/Release/`。运行以下命令可将程序和所需运行库打包到 `dist/`。

```powershell
.\scripts\package-prototype.ps1 -SkipWindowsBuild
```
