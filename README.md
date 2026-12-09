# SSH 反代管理

Windows 托盘工具。通过 SSH 反向端口转发，让远端 Linux 上的 Codex 和 Antigravity 使用 Windows 上已经运行的 HTTP 代理。每台服务器可独立启动、停止、检测隧道并自动重连。

## 适配环境

| 位置 | 要求 |
| --- | --- |
| 本机 | Windows 10 / 11、Windows PowerShell 5.1、Windows OpenSSH 客户端，以及监听本机回环地址的 HTTP 代理（如 FlClash） |
| 远端 | Linux，SSH 服务端允许反向端口转发并支持仅监听回环地址，已安装 `bash`、`base64`、`awk` 和 `ss`（通常来自 iproute2） |
| 可选功能 | 检测 OpenAI / Google 需要远端 `curl`。管理应用的启动规则需要远端 Python 3 和 Bash 或 Zsh 登录 Shell。Bash 的登录配置需加载 `~/.bashrc` |

## 使用

1. 在 Windows 的 `~/.ssh/config` 中配置服务器别名并验证能直接登录，例如 `ssh my-server`。也可使用带 `ProxyJump` 的别名。工具使用非交互 SSH，需提前确认主机密钥并配置好认证。
2. 把仓库克隆到可写目录，双击 `Launch.vbs`。如果下载 ZIP 后 Windows 阻止脚本运行，可在 ZIP 的文件属性中解除锁定，再解压。在「添加服务器」中填入 SSH 别名和两个端口，再点「启动」。默认把远端 `127.0.0.1:17890` 转发到本机 `127.0.0.1:7890`，两个端口均可自定义。
3. 如需让远端 Codex 或 Antigravity 在启动时自动选用隧道，点「读取远端配置」，勾选应用后点「应用到远端」，再重启对应应用。工具会备份已有的 `~/.bashrc` 或 `~/.zshrc`，写入仅在选中应用启动且反代端口在监听时生效的规则。

关闭窗口会收进托盘。托盘「退出」会停止监控和重连，已建立的隧道会继续运行。要关闭隧道，请先点「停止本工具启动的隧道」。

启动失败时可双击 `Launch.cmd` 查看错误。运行 `powershell.exe -NoProfile -File .\Test-ProxyManager.ps1` 可执行离线自测。
