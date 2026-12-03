# Unlimited-SVG for Mac

[English](README.md)

Unlimited SVG 是 Baidu Unlimited-SVG 的非官方 macOS 原生客户端。它通过 MLX 在 Apple Silicon Mac 上将图片转成可编辑 SVG。

- SwiftUI 双栏工作区，支持原图对比、同步缩放、透明网格、查看源码、复制和导出。
- 本地流式生成，支持停止并保留可用的部分 SVG。
- 可导入现有权重，也可自动下载。支持 Hugging Face → ModelScope 回退、断点续传和 SHA‑256 校验。
- 模型就绪后可以离线转换。应用自带推理运行时，可从「应用程序」直接打开。
- 支持简体中文和英文，默认跟随系统。

## 安装与使用

需要 **Apple Silicon Mac 和 macOS 27 或更新版本**。建议使用配有 16 GB 统一内存的 Mac。

正式发布后，从 GitHub Releases 下载已签名和公证的 `UnlimitedSVG.dmg`，打开并将 `UnlimitedSVG.app` 拖入「应用程序」。开发者也可以从源码构建本地验证包。

1. 启动应用后，下载推荐的 Q8，或点击「导入…」选择已有的完整模型目录。下载来源选择「自动」时会按可用性回退到 ModelScope。
2. 将图片拖入窗口，使用 ⌘O 打开图片，或用 ⌘V 粘贴图片。
3. 按 ⌘↩ 生成，按 Esc 停止。可在「源码」查看结果，按 ⌘S 导出 SVG。

工具栏默认使用「自适应」，检测到生成循环时会在本机回滚并恢复。「快速」使用原有的单次解码。「精细（实验性）」会评估渲染结果并尝试少量局部矢量修复，只保留通过质量评估的改进。

| 模型 | 下载大小 | 建议统一内存 |
| --- | ---: | ---: |
| Q8（推荐） | 3.57 GB | 16 GB |
| BF16 | 6.68 GB | 16 GB |

下载大小包含必要的分片、分词器、配置、索引和许可证。精确字节数、固定版本及校验值见[模型清单](UnlimitedSVG/Resources/Models.json)，内存与性能实测见[验证报告](docs/validation.md)。

默认数据目录是 `~/Library/Application Support/UnlimitedSVG/`。可在设置中更改后续下载的模型存放位置、打开数据目录、删除应用下载的模型、移除导入引用，或清理下载缓存和应用数据。导入的原始模型文件夹留在原位置。

## 构建与测试

源码构建需要 Xcode 27 和其 Metal Toolchain。Xcode 会按锁定版本解析 Swift Package，并编译 MLX 所需的 Metal 着色器。

```sh
scripts/test.sh
scripts/build-app.sh
scripts/package-dmg.sh
```

本地验证产物为 `dist/UnlimitedSVG.app` 与 `dist/UnlimitedSVG.dmg`。也可在 Xcode 中编译 SwiftUI 界面以进行开发调试。Metal 配置、GPU 集成测试、签名、公证及发布草稿流程见[开发与发布说明](docs/build-release.md)。

## 架构与署名

SwiftUI 提供工作区，Swift Package 负责模型管理和进程内推理。ImageIO 解码输入图片，MLX Swift 通过 Metal 运行 Q8 或 BF16 模型，WebKit 在图片模式下渲染经过清理的 SVG。详见[原生推理架构](docs/inference.md)。

原始模型由 [Baidu](https://github.com/baidu/Unlimited-SVG) 发布，MLX 实现与模型转换由 [Anionex](https://github.com/Anionex/unlimited-svg-mlx) 提供。应用采用 [MIT 许可证](LICENSE)。来源及许可详见[第三方声明](THIRD_PARTY_NOTICES.md)。
