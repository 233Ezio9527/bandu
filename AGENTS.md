# 伴读项目约定

- 用户于 2026-11-06 明确要求取消安卓版，后续仅构建、打包和提供 Windows 版。不要安排 Android 构建、验证或交付，除非用户明确恢复安卓版工作。
- `scripts/package-prototype.ps1` 默认仅打包 Windows；不要启用 Android 打包选项。
- 页面、真实拖放和设备体验由用户集中验收。继续必要的代码修改、数据测试、静态检查和 Windows 构建；不要自行启动应用或运行页面／原生 UI 测试。
- 当前开发源码就在本仓库。换电脑后先阅读 `docs/DEVELOPMENT_HANDOFF.md` 和 `CURRENT_STAGE.json` 的 `development`；目录名中的 v058 不代表当前应用版本。
- 公司电脑的交付候选包和完整历史状态记录仍放到 `C:/Users/Admin/Documents/ChatGPT/伴读/`；该目录中的旧应用源码不是当前开发源码。其他电脑的候选包保留在本仓库 `dist/`，不需要创建公司电脑的用户目录。
- 源码与可移植开发状态随 Git 同步；继续开发时更新本仓库 `CURRENT_STAGE.json` 和交接说明。构建缓存、安装包、个人书库和凭证不入库。
- 用户于 2026-11-06 决定两个大资源文件由 U 盘转移，不上传 GitHub；按 `docs/USB_ASSETS.md` 补齐并校验后再构建。不要删除公司电脑上的这两个文件，也不要强制加入 Git。
