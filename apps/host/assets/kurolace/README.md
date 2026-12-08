# Kurolace Memory Models（内置权重）

此目录随宿主分发，不需要用户下载。模型只在对应 AI 的“Kurolace 语义检索”开关开启后按需加载。

| 目录 | 文件 | 字节 | SHA-256 |
| --- | --- | ---: | --- |
| `kurolace-embed-small-zh-v1.1` | `model_quantized.onnx` | 23,991,106 | `68e29cf60aadf478ef8fd4479d53e050149614ecce6db5aeca2363a7b8bc5c3f` |
| `kurolace-embed-small-zh-v1.1` | `vocab.txt` | 109,540 | `45bbac6b341c319adc98a532532882e91a9cefc0329aa57bac9ae761c27b291c` |
| `kurolace-reranker-tiny-zh-v1` | `model_quantized.onnx` | 24,271,371 | `cfb9a598cdf921019b8a49457b40d8f67b8ab46ec2ff7fa2bbc874c0ef2e9961` |
| `kurolace-reranker-tiny-zh-v1` | `vocab.txt` | 109,540 | `45bbac6b341c319adc98a532532882e91a9cefc0329aa57bac9ae761c27b291c` |

- 上游代码与文档：Apache-2.0，<https://github.com/bxybfy-hash/kurolace-memory-models>。
- 权重来源：<https://huggingface.co/kurolace/kurolace-embed-small-zh-v1.1>、<https://huggingface.co/kurolace/kurolace-reranker-tiny-zh-v1>。
- 许可全文：`licenses/Kurolace-Apache-2.0.txt`。
- 权重附加限制：上游 README 仅允许学习、研究与个人项目交流；商业部署前须自行核验上游公开数据集（PsyQA/SoulChat/NaturalConv/LCQMC/LCCC 等）许可。本仓库按所有者确认的非商业个人项目使用；用途变化前须重新核验。
- 完整性测试：`apps/host/test/kurolace_assets_test.dart` 会拒绝任一文件哈希不一致。
- 部署：`assets/kurolace/` 必须与宿主可执行文件或工作目录一起分发；可用 `JY_KUROLACE_ASSET_DIR` 覆盖模型根目录。