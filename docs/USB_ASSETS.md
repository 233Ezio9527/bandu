# 用 U 盘补齐两个本地资源文件

更新日期：2026-11-06。用户决定以下两个文件不上传 GitHub，改用 U 盘在两台电脑之间传递。家里克隆仓库后，需要把文件原样放回对应位置，**两个文件都补齐并通过校验前不要构建项目**。

## 文件清单

以下路径均相对于仓库根目录；大小与 SHA256 根据公司电脑当前文件计算。

| 仓库相对目标路径 | 字节大小 | SHA256 |
| --- | ---: | --- |
| `assets/fonts/BanduReportSC-Regular.ttf` | 10596336 | `d76adc390e61795da6fca2bfb440f25e235a69151a7c2dd95bfade034ee716d9` |
| `third_party/pdfrx/assets/pdfium.wasm` | 5231809 | `5b2cbb18e9dc361dae375e971c7e75f7306d39b7749ad4fced475579e6a549df` |

## 拷贝步骤

1. 在公司电脑的当前开发源码目录中找到上表两个文件。将它们复制到 U 盘，保留相同的目录层级，例如 U 盘 `bandu-assets/` 下分别放置 `assets/fonts/BanduReportSC-Regular.ttf` 和 `third_party/pdfrx/assets/pdfium.wasm`。
2. 在家里先克隆 GitHub 私有仓库，确认打开的是仓库根目录。
3. 从 U 盘把两个文件原样复制到上表所列的仓库相对路径。缺少目录时先创建对应目录；不要更改文件名，不要用其他版本的同名字体或 WASM 文件替代。
4. 在仓库根目录打开 PowerShell，运行下面的校验。只有两个文件都输出“校验通过”，才继续按 `docs/DEVELOPMENT_HANDOFF.md` 配置环境和构建。

## PowerShell 校验

```powershell
$banduUsbAssets = @(
    @{
        Path = 'assets/fonts/BanduReportSC-Regular.ttf'
        Bytes = 10596336
        SHA256 = 'd76adc390e61795da6fca2bfb440f25e235a69151a7c2dd95bfade034ee716d9'
    },
    @{
        Path = 'third_party/pdfrx/assets/pdfium.wasm'
        Bytes = 5231809
        SHA256 = '5b2cbb18e9dc361dae375e971c7e75f7306d39b7749ad4fced475579e6a549df'
    }
)

foreach ($banduAsset in $banduUsbAssets) {
    if (-not (Test-Path -LiteralPath $banduAsset.Path -PathType Leaf)) {
        throw "缺少文件：$($banduAsset.Path)。请先从 U 盘补齐，不要构建。"
    }
    $banduAssetFile = Get-Item -LiteralPath $banduAsset.Path -ErrorAction Stop
    $banduAssetHash = Get-FileHash -LiteralPath $banduAsset.Path -Algorithm SHA256 -ErrorAction Stop
    if ($banduAssetFile.Length -ne $banduAsset.Bytes -or $banduAssetHash.Hash -ine $banduAsset.SHA256) {
        throw "文件大小或 SHA256 不匹配：$($banduAsset.Path)。请重新拷贝，不要构建。"
    }
    Write-Output "校验通过：$($banduAsset.Path)"
}
```

Git 拉取和推送不会传递这两个文件。以后若主动更新它们，需要同步更新本清单的大小与 SHA256，并再次用 U 盘将相同文件带到另一台电脑。
