# Unlimited-SVG for Mac

[English](README.md)

Unlimited SVG 是 Baidu Unlimited-SVG 的非官方 macOS 原生客户端。它通过 MLX 在 Apple Silicon Mac 上将图片转成可编辑 SVG。

- SwiftUI 双栏工作区，支持原图对比、同步缩放、透明网格、查看源码、复制和导出。
- 本地流式生成，支持停止并保留可用的部分 SVG。
- 可导入现有权重，也可自动下载。支持 Hugging Face → ModelScope 回退、断点续传和 SHA‑256 校验。
- 模型就绪后可以离线转换。应用自带推理运行时，可从「应用程序」直接打开。
- 支持简体中文和英文，默认跟随系统。

## 安装与使用

需要 **Apple Silicon Mac 和 macOS 27 或更新版本**。内置的 MLX Metal 二进制文件要求 macOS 27。建议使用配有 16 GB 统一内存的 Mac。

正式发布后，从 GitHub Releases 下载已签名和公证的 `UnlimitedSVG.dmg`，打开并将 `UnlimitedSVG.app` 拖入「应用程序」。开发者也可以从源码构建本地验证包。

1. 启动应用后，下载推荐的 Q8，或点击「导入…」选择已有的完整模型目录。下载来源选择「自动」时会按可用性回退到 ModelScope。
2. 将图片拖入窗口，使用 ⌘O 打开图片，或用 ⌘V 粘贴图片。
3. 按 ⌘↩ 生成，按 Esc 停止。可在「源码」查看结果，按 ⌘S 导出 SVG。

| 模型 | 下载大小 | 建议统一内存 |
| --- | ---: | ---: |
| Q8（推荐） | 3.57 GB | 16 GB |
| BF16 | 6.68 GB | 16 GB |

下载大小包含必要的分片、分词器、配置、索引和许可证。精确字节数、固定版本及校验值见[模型清单](UnlimitedSVG/Resources/Models.json)，内存与性能实测见[验证报告](docs/validation.md)。

默认数据目录是 `~/Library/Application Support/UnlimitedSVG/`。可在设置中更改后续下载的模型存放位置、打开数据目录、删除应用下载的模型、移除导入引用，或清理下载缓存和应用数据。导入的原始模型文件夹留在原位置。

## 构建与测试

源码开发需要 Xcode 27 和 [uv](https://docs.astral.sh/uv/)。打包脚本会将固定版本的 Python 和推理依赖嵌入应用。首次构建时从 Python Build Standalone 和 PyPI 获取这些构建依赖。

```sh
swift test
scripts/build-app.sh
scripts/package-dmg.sh
```

本地验证产物为 `dist/UnlimitedSVG.app` 与 `dist/UnlimitedSVG.dmg`。也可在 Xcode 中编译 SwiftUI 界面以进行开发调试。已有构建依赖复用、GPU 集成测试、签名、公证及发布草稿流程见[开发与发布说明](docs/build-release.md)。

## 架构与署名

Swift 负责 macOS 界面、图片导入与预览、下载、校验、推理调度及 SVG 处理。内置的 Python MLX worker 按需启动，运行参考推理实现，并通过私有标准输入输出传递消息。WebKit 仅在图片模式下渲染经过清理的 SVG。原生迁移评估见[推理实现说明](docs/inference.md)。

原始模型由 [Baidu](https://github.com/baidu/Unlimited-SVG) 发布，MLX 实现与模型转换由 [Anionex](https://github.com/Anionex/unlimited-svg-mlx) 提供。应用采用 [MIT 许可证](LICENSE)。来源及许可详见[第三方声明](THIRD_PARTY_NOTICES.md)。
