# ADR-0001: 有限窗口中的固定分页与翻页输入

## Status

Accepted。原文边界、回收段恢复、双端交互、原生和 Release 大文件验证通过；完整阶段回归 1142 项通过。Android 真机与前台性能测量仍按下述限制留待设备验证。

## Date

2026-10-19

## Engine Compatibility

| Field | Value |
|---|---|
| Engine | 当前工具链 Flutter 3.47.7 / Dart 3.13.5；项目约束来自 pubspec.yaml |
| Domain | UI、Rendering、Input、Navigation |
| Knowledge Risk | 以实际安装 SDK 源码和测试验证为准；本应用没有游戏引擎参考库，不能捏造其版本风险等级 |
| References Consulted | lib/ui/continuous_reader.dart、lib/ui/epub_surface.dart、lib/data/reader_experience.dart；实现前继续核对本地 SDK 的 RenderParagraph、TextPosition、ScrollController 和 KeyEvent API |
| Post-Cutoff APIs Used | 不依据训练记忆采用新 API；新增调用必须由当前 SDK 静态检查和运行验证确认 |
| Verification Required | 精确行边界、Unicode、不同样式与过滤、正反向翻页、图片位置、选文、Win/Android 布局与生命周期、Release 大文件内存 |

## ADR Dependencies

| Field | Value |
|---|---|
| Depends On | 无既有编号 ADR；依赖已实现的原文坐标、有限数据库窗口、ContinuousReader 与 EpubVisualPosition |
| Enables | 冻结第一版中的固定分页、翻页手势、键盘和可选音量键 |
| Blocks | 固定分页交付，在本记录的验证条件通过前不得标为完成 |
| Ordering Note | 先验证边界算法，再接入控件与平台输入；0.53 的封存与交付不改写 |

## Context

### Problem Statement

目前小说可连续滚动并按章节切换，尚未提供固定分页阅读。需要补齐已确认的阅读方式，继续支持超长小说、EPUB 排版和稳定选文。

### Constraints

- Windows 10 x64 先行，Android 10 起与平板共用 Flutter 阅读实现。
- 原文位置继续采用不可变来源内的 UTF-16 坐标；分页、过滤和排版不能修改原文或授予已读权限。
- 用户已授权代理判断技术细节并持续开发；技术选择和可逆文件写入无需重复询问。
- 按书保存配置；旧配置默认连续滚动，历史、解释、进度和备份保持可读。
- 不生成整本书的布局对象，也不依赖第二套 WebView 阅读进程。

### Requirements

- APP-READ-001：连续滚动和固定分页可切换。
- APP-READ-002：翻页支持明确控件、点击区域、手势及键盘；安卓音量键必须主动开启。
- APP-READ-003：无动画与平滑滑动可选；尺寸和排版变化后保持原文或图片锚点。
- APP-READ-004：正文不能因边界计算丢字，跨段选文、过滤、可见范围与两秒已读规则继续成立。
- APP-PERF-001：分页状态有明确上限，大文件完整应用内存要实测，不靠强制 GC 或裁剪工作集达标。

## Decision

沿用 ContinuousReader、同一套 EpubSurface 和实际渲染几何。先在原型中验证行边界：由 RenderParagraph 的实际换行和原文映射求出下一页开头，图片继续使用文档、资源、重复序号和图内比例锚点。页尾不展示被切断的文字行；该区域也不能被计为可见已读。

下一页和上一页使用有限滚动视口，不为每页复制整章。只保留至多 64 个与当前排版配置对应的 SourceAnchor；不把旧滚动像素当作历史身份。Sliver 在回收内容段后会改变像素估算，实测已复现旧像素跳回错误原文的问题。如果目标锚点已离开已排版窗口，就通过数据库的原文偏移索引定位其块号，重新构建以该位置为中心的有限窗口，保留其余原文锚点。相邻预取为一屏加 128 像素，分页操作等待真实排版完成；超出历史缓存时由附近实际排版求上一页。全书页码不是原文身份，改变字号或窗口后必须失效重算。

选文区位于翻页手势识别器外层，触屏的横向翻页识别器置于选文区内部，防止 SelectableRegion 抢走全部横扫。鼠标拖动继续交给选文，长按与选择手柄继续保留。文字分页在恢复时对齐完整行顶部，图片继续保留图内锚点。

平滑滑动优先使用当前滚动方向的原生 ScrollPosition 动画，避免为过渡截取和保存整页位图。按书保存模式与输入选项；音量键默认关闭，只在本书阅读路由可见、应用前台且没有编辑输入时接管，退出和切后台立即归还。

### Architecture Diagram

ReaderExperience → 翻页输入准入 → 有限页面锚点控制 → ContinuousReader → EpubSurface 实际行/图片几何 → 原文坐标。

已读与 AI 准入继续独立读取真正可见的原文范围，不读取页号或翻页次数。

### Key Interfaces

拟增加 `ReaderExperience.readingMode`、`pageAnimation`、`tapToTurn`、`swipeToTurn`、`volumePageTurns`。默认分别为 `scroll`、`none`、开启、开启、关闭。

分页控制接收前进或后退方向，返回可验证的 SourceAnchor。行边界几何与图内位置由 EpubSurface 提供；配置变化使页面缓存失效。Android 使用本应用的 MethodChannel 启用/禁用音量输入，只传递方向，不传书籍正文。最终接口名称随验证后的实现同步更新本文。

## Alternatives Considered

### Alternative 1: 全书提前排版和保存所有页

- Description：对整书构建 TextPainter 或页面树，先得到总页数。
- Pros：全书页数容易显示，返回上一页简单。
- Cons：排版成本随原文长度增长，字号或窗口变化时重做；重复实现 EPUB 样式与过滤映射。
- Rejection Reason：不符合低内存和大文件优先目标。

### Alternative 2: 独立 HTML / WebView 分页引擎

- Description：通过另一套浏览器布局提供小说分页。
- Pros：可借用网页样式和列布局。
- Cons：原文坐标、选文、过滤、图片锚点和双端进程预算需要重新验证。
- Rejection Reason：当前没有必要承担第二套阅读引擎的迁移与内存成本。

## Consequences

### Positive

- 原文坐标和排版复用，连续与分页模式可共享进度。
- 页缓存有界，无需等待整本书排完。
- 图片、过滤和伴读保持同一套来源规则。

### Negative

- 不提供永久稳定的全书总页号；排版变化会使旧页边界失效。
- 借助真实渲染几何，翻页需等待目标窗口加载和排版，必须处理取消和连续输入。

### Risks

- 软换行、段落分隔和复杂 Unicode 导致漏字：以原文覆盖测试验证逐页范围，并核对 SDK 的 caret affinity。
- 页尾遮盖与已读计算不一致：使用同一有效阅读矩形，并在重排时重置稳定停留计时。
- 图片和巨大标题高于一屏：允许按图片比例或可渲染边界推进，任何前进操作必须有实际位置进展。
- 选文与翻页手势冲突：保留长按与拖选，选择和编辑时不抢占对应输入。
- 平台音量事件残留：路由、前后台及销毁均停用，并验证默认关闭。

## GDD Requirements Addressed

本项目是阅读应用，没有游戏 GDD；上面的 APP 编号映射到本会话已确认需求及 README 的阅读、选文、双端和内存基线，不编造游戏设计文件。

## Performance Implications

- CPU：只处理当前及相邻窗口，不能以整书长度决定等待时间。本轮验证完整操作与内存，边界算法的独立 CPU 耗时和前台 FPS 仍需专项测量，不把后台诊断当作该项证明。
- Memory：页锚点最多 64 个，不增加整书布局缓存；完整应用测量记录工作集、私有提交和图片缓存。
- Load Time：按需加载邻近窗口，打开旧书不预排全书。
- Network：分页和输入完全本地，不触发 AI 或额外用量。

## Migration Plan

保持 schema 28，以已有按书设置 JSON 添加兼容默认值。先接入关闭状态下的接口及测试，再启用可选分页；不改写已有原文、划线、历史或 AI 输出。复制偏好保留目标书的阅读位置，来源更新清除来源专属锚点。

## Validation Criteria

1. 核对软换行、硬换行、不同字号/标题、中文/外语、emoji 与过滤后的页边界；按页遍历原文必须无遗漏。
2. 前后翻、缓存超限、章节边界及尺寸重排均有确定行为，不循环卡在同一位置。
3. Windows/Android 四尺寸下验证控件、手势、键盘、选文和设置保留。
4. Android 音量通道与生命周期可自动验证；按此前约定保留真机触控与 PSS 未测限制。
5. Windows 原生与 Release 大文件完整应用测量通过后，才更新 Status 与交付说明。

## Related Decisions

- docs/architecture/summary-discussion.json：与本记录相互独立。
- lib/ui/continuous_reader.dart、lib/ui/epub_surface.dart：当前实现依据。
- 审阅模式 lean；没有配置游戏引擎 specialist，按技能跳过该步骤；TD-ADR 按 lean 跳过。未创建无既有约束依据的游戏架构注册表。
- 独立架构覆盖审查按技能要求留待新的会话执行 `/architecture-review`，不把本会话自审称作独立审查。
