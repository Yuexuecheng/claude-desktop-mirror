# Claude Desktop Verified Mirror

本仓库通过 GitHub Actions 从 Anthropic 官方下载 Claude Desktop 的 Code 和 Cowork 组件，并在发布前校验 SHA256。

- `target.json`：当前 Claude Desktop 对应的 VM 与 Claude Code 版本。
- `SHA256SUMS.txt`：全部压缩文件的官方校验值。
- GitHub Release：经过校验的完整组件文件。
- Gitee Release：按 32 MiB 分片的国内镜像；`gitee-manifest-v2.json` 记录分片、整文件和 Release 分组。

工作流每天检查一次，也可以在 Actions 页面手动触发。Gitee 写入凭据只保存在 GitHub Secret `GITEE_TOKEN` 和本机 DPAPI 加密文件中，不应提交到仓库。
