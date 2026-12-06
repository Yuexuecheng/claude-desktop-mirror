# Claude Desktop Verified Mirror

本仓库通过 GitHub Actions 从 Anthropic 官方下载 Claude Desktop 的 Code 和 Cowork 组件，并在发布前校验 SHA256。

- `target.json`：当前 Claude Desktop 对应的 VM 与 Claude Code 版本。
- `SHA256SUMS.txt`：全部压缩文件的官方校验值。
- GitHub Release：经过校验的完整组件文件。
- Gitee Release：按 32 MiB 分片的国内镜像；`gitee-manifest-v2.json` 记录分片、整文件和 Release 分组。

工作流每天检查一次，也可以在 Actions 页面手动触发。Gitee 写入凭据只保存在 GitHub Secret `GITEE_TOKEN` 和本机 DPAPI 加密文件中，不应提交到仓库。

GitHub 托管运行器跨境外传 Gitee 大文件时会发生连接中断，因此 Gitee 自动同步以清单和小元数据为主。本机同步脚本会先读取 Gitee 清单，再依次尝试 Gitee 分片、`ghfast.top`、`gh-proxy.com` 和 GitHub 官方地址，并在安装前校验分片及整文件 SHA256。只有已安装的 Claude Desktop 与清单记录的版本一致时才会补装 Code/Cowork 组件。
