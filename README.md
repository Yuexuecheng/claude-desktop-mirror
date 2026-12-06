# Claude Desktop Verified Mirror

本仓库通过 GitHub Actions 从 Anthropic 官方下载 Claude Desktop 的 Code 和 Cowork 组件，并在发布前校验 SHA256。

- `target.json`：当前 Claude Desktop 对应的 VM 与 Claude Code 版本。
- `SHA256SUMS.txt`：全部压缩文件的官方校验值。
- GitHub Release：经过校验的组件文件。

工作流每天运行一次，也可在 Actions 页面手动触发。
