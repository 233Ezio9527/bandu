"""Prepare stage documentation only after the complete regression and memory gates."""
import argparse
import json
from pathlib import Path
import re

p = argparse.ArgumentParser()
p.add_argument('--tests', type=Path, required=True)
p.add_argument('--analysis', type=Path, required=True)
p.add_argument('--memory', type=Path, required=True)
a = p.parse_args()
root = Path(__file__).resolve().parent.parent
assert root.drive.upper() == 'D:' and root.name == 'bandu-build-v055-source'
assert 'version: 0.55.0+55' in (root / 'pubspec.yaml').read_text(encoding='utf-8')
log = a.tests.read_text(encoding='utf-8-sig')
passed = re.findall(r'(\d+):(\d+) \+(\d+): All tests passed!', log)
assert passed, 'A complete passing test run is required'
minutes, seconds, count = map(int, passed[-1])
assert count >= 1197
analysis = json.loads(a.analysis.read_text(encoding='utf-8-sig'))
assert analysis['verified'] and not analysis['diagnostics'] and analysis['diagnosticFiles'] >= 482
memory = json.loads(a.memory.read_text(encoding='utf-8-sig'))
assert memory['verified'] and memory['private250MiBTargetMet'] and memory['perBookLiveOrSavedBoundaryChecked']
assert memory['sourceUnits'] == 20000000 and memory['initialAttachments'] == 160
native = json.loads((root / 'artifacts/native-v055-context-r5-audit.json').read_text(encoding='utf-8'))
review = json.loads((root / 'artifacts/native-v055-context-r5-reviewed.json').read_text(encoding='utf-8-sig'))
parity = json.loads((root / 'artifacts/native-v055-production-parity-r6.json').read_text(encoding='utf-8'))
assert native['verified'] and review['verified'] and parity['normalApplicationCodeUnchanged']
base = root.parent / 'bandu-build-v054-source'
delivered = json.loads((base / 'artifacts/stage-v054-delivered.json').read_text(encoding='utf-8-sig'))
assert delivered['delivered'] and not delivered['completeV1']
metrics = memory['metrics']
prefix = f'''# 伴读 0.55：多片段点子上下文与跨书总结

- 一个点子可附带多段本书原文或 AI 解读，逐项查看出处、移除并保存。最多 8 项（含旧解释项），单项 8000、合计 24000 个 UTF-16 单元。原文与 AI 解读分别展示，AI 片段支持 Markdown。
- 原文选区可直接进入新点子；也可从阅读标记或解释历史选择片段。修改前版本、原始点子和已经生成的讨论快照保留。草稿自动保存、切后台和退出共用串行队列；慢速读取、失败重试和快速退出不会覆盖原草稿，兼容旧版纯文本草稿。
- 跨书灵感总览支持选择最多 20 条点子总结。开始前明确选择使用哪本来源书的模型、语气和提示词，用量也只记到该书。各来源书独立执行防剧透和过滤检查，只整理所选点子及允许的片段，不自动检索整书。
- 默认严格模式：打开的书可使用真实可见区间；关闭的书只使用保存位置之前实际已读的内容。连续旧已读范围不会放宽回退后的边界。后方旧已读内容仅在该书明确开启“历史实际已读范围”后使用。主动查看旧片段仍不能授权发送。
- 关闭的文字层 PDF 使用保存页的规范文字起点，结合实际已读记录核验；不再误用小说的偏移。空白页、回退、旧页码配置和未完成索引均有专项回归，页面滚动比例不会自动放宽权限。
- 总结追问保留原始点子快照，来源设置或过滤规则变化后阻止旧分支继续派发。任一来源书暂停或进入回收站也会阻止新请求。
- 上下文出处页支持回到对应原文并高亮，跳转前核对当前权限和原文。Markdown／JSON 导出、总结 PDF 与完整备份保留新片段、原文坐标及历史；schema 29 兼容旧书库。原有存储统计自动计入这些字段。
- 点子总览改用统一惰性滚动，手机横屏弹出键盘后仍可查看列表。

验证：{count} 项完整自动化测试通过（{minutes} 分 {seconds} 秒），{analysis['diagnosticFiles']} 个 Dart 文件零诊断。Windows 原生流程覆盖移除上下文保留历史、跨书归属和精确原文跳转；手机横竖屏、平板及 Windows／Android 界面变体通过相关回归。正常 Windows／Android 包仍需按构建和包校验记录确认。

Release 独立工作负载：2000 万 UTF-16 单元原书（56,800,000 字节）、20 条点子、初始 160 个原文／AI 上下文，4 轮编辑、草稿、跨书总结与追问；8 次离线合成响应，真实 API 请求为 0。{memory['phases']} 个阶段、{memory['samples']} 次 OS 采样；采样工作集峰值 {metrics['peakWorkingSetMiB']:.1f} MiB、私有提交峰值 {metrics['peakPrivateCommitMiB']:.1f} MiB，进程生命周期峰值分别为 {metrics['osPeakWorkingSetMiB']:.1f}／{metrics['osPeakPrivateCommitMiB']:.1f} MiB。逐段核对原文、冻结输入、各书保存位置与真实可见区间，封存 {memory['sourceAndBinaryFiles']} 个源码／资源／二进制文件。

此测量使用隐藏窗口、实际应用和回调操作，没有强制 GC 或工作集裁剪；不代表前台 FPS、GPU、安卓真机 PSS 或长时间使用。安卓真机仍按约定暂缓，先验证 APK 与布局。采样脚本的修订及被替代记录均保留，不把它们当作当前候选的通过证据。

完整第一版仍在推进：旧原文和 AI 结果的选择性清理及引用预览、备份选择性跳过／替换／复制及嵌入身份映射、最终需求对应检查尚待完成。以下保留已交付阶段记录。

---

'''
(root / 'README.md').write_text(prefix + (base / 'README.md').read_text(encoding='utf-8'), encoding='utf-8')
adr = root / 'docs/architecture/adr-0002-idea-context-and-cross-book-summaries.md'
text = adr.read_text(encoding='utf-8')
old_status = 'Proposed。0.54 已完成交付；0.55 已完成实现、核心及双端布局测试和 Windows 原生流程验证，Release 内存、全量回归和打包仍在进行。本文不代表阶段已交付。'
assert old_status in text
adr.write_text(text.replace(old_status, f'Accepted。多上下文、逐书跨书范围与 PDF 保存页边界、双端布局、Windows 原生流程和 Release 大文件负载通过；完整回归 {count} 项通过。分发包与完整第一版的状态另见阶段记录，安卓真机仍按约定暂缓。'), encoding='utf-8')
result = {'verified': True, 'version': '0.55.0+55', 'schema': 29,
          'fullTests': count, 'fullTestSeconds': minutes * 60 + seconds,
          'staticFiles': analysis['diagnosticFiles'], 'memoryAudit': str(a.memory.resolve()),
          'normalPackagesStillRequireVerification': True, 'completeV1': False}
output = root / 'artifacts/readme-v055-prepared.json'
assert not output.exists()
output.write_text(json.dumps(result, ensure_ascii=False, indent=2), encoding='utf-8')
print(json.dumps(result))
