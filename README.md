# Asari AI Registration Console

一个跨平台的 Python 本地 Web 控制台（支持 macOS / Linux / Windows），用于管理 Asari AI (`https://platform.asari.ai`) 账号注册、邮箱自动取件验证、邀请码配额轮换、API Key 创建与余额查询。

## 功能特性

- **跨平台 Python 3 实现**：基于标准库 `http.server` (`ThreadingHTTPServer`) + `requests[socks]`，支持 macOS、Linux 与 Windows。
- **多方式导入邮箱与取件地址**：
  - 支持从 `icloud.22y.uk` 一键同步全部启用别名与取件链接（自动去重）。
  - 支持单条添加、批量粘贴（逗号 / 空格 / `|` / `----` / JSON）及 `.txt` / `.csv` / `.json` 文件导入。
- **全局代理支持**：原生支持 `socks5h://`（远程 DNS 解析）、`socks5://`、`http://`、`https://` 代理（含账密认证）及一键连通性测速。
- **并发注册支持**：支持配置 1–20 个并发注册线程，并通过线程安全的邀请码配额预留与自动释放机制防止超额使用。
- **邀请码配额池**：支持配置多个邀请码，每个邀请码默认上限 10 个，满额自动切换，并支持清理已满/清空邀请码，以及开启自动将已注册账号的新邀请码加入池中。
- **全自动后置流程**：
  - 绑定邀请码 Cookie (`__Host-platform_referral`)
  - 生成 16 位强随机密码并完成 Firebase 注册与发信
  - 直连轮询取件接口 (`?body=1`) 提取最新 `oobCode` 并核销（自动跳过失效旧码）
  - 刷新 ID Token 并建立平台会话 (`__Host-platform_session`)
  - 自动获取本账号专属邀请码、创建名为 `app` 的 API Key、查询并记录 USD 余额
- **本地存储与导出**：所有数据保存在本地 `accounts.json`（已被 `.gitignore` 忽略），支持按状态筛选、搜索及导出 `TXT` / `CSV` / `JSON`。

## 环境要求与安装

- Python 3.9+
- 安装依赖：

```bash
pip install -r requirements.txt
```

## 快速开始

1. 克隆或下载本项目到本地，并安装依赖 `pip install -r requirements.txt`。
2. （可选）参考 `config.example.json` 了解配置项，首次启动会自动生成 `config.json`。
3. 启动控制台：
   - **macOS / Linux**：运行 `./start_console.sh` 或直接执行：
     ```bash
     python3 console_server.py --open
     ```
   - **Windows**：双击 `start_console.bat` 或运行 `python console_server.py --open`。
4. 浏览器访问：
   ```text
   http://127.0.0.1:18888/
   ```

### 命令行参数

- `--host`：绑定地址（默认 `127.0.0.1`）
- `-p`, `--port`：监听端口（默认 `18888`）
- `--data-dir`：指定 `config.json` 与 `accounts.json` 的存储目录（默认为脚本所在目录）
- `--open`：启动后自动在默认浏览器打开控制台页面

## 安全说明

- 本仓库已通过 `.gitignore` 排除 `accounts.json`、`config.json` 等包含真实邮箱、密码、API Key、代理密钥及取件 Token 的本地文件。
- 请勿将个人凭据提交到公共仓库。
