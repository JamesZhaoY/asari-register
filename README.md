# Asari AI Registration Console

一个零依赖的 Windows PowerShell 本地 Web 控制台，用于管理 Asari AI (`https://platform.asari.ai`) 账号注册、邮箱自动取件验证、邀请码配额轮换、API Key 创建与余额查询。

## 功能特性

- **零依赖开箱即用**：基于 Windows PowerShell 5.1 (`HttpListener`) + 原生 `curl.exe`，无需安装 Node.js 或 Python 依赖。
- **多方式导入邮箱与取件地址**：
  - 支持从 `icloud.22y.uk` 一键同步全部启用别名与取件链接（自动去重）。
  - 支持单条添加、批量粘贴（逗号 / 空格 / `|` / `----` / JSON）及 `.txt` / `.csv` / `.json` 文件导入。
- **全局代理支持**：原生支持 `socks5h://`（远程 DNS 解析）、`socks5://`、`http://`、`https://` 代理（含账密认证）及一键连通性测速。
- **邀请码配额池**：支持配置多个邀请码，每个邀请码默认上限 10 个，满额自动切换，并可开启自动将已注册账号的新邀请码加入池中。
- **全自动后置流程**：
  - 绑定邀请码 Cookie (`__Host-platform_referral`)
  - 生成 16 位强随机密码并完成 Firebase 注册与发信
  - 直连轮询取件接口 (`?body=1`) 提取最新 `oobCode` 并核销（自动跳过失效旧码）
  - 刷新 ID Token 并建立平台会话 (`__Host-platform_session`)
  - 自动获取本账号专属邀请码、创建名为 `app` 的 API Key、查询并记录 USD 余额
- **本地存储与导出**：所有数据保存在本地 `accounts.json`（已被 `.gitignore` 忽略），支持按状态筛选、搜索及导出 `TXT` / `CSV` / `JSON`。

## 快速开始

1. 克隆或下载本项目到本地。
2. （可选）参考 `config.example.json` 了解配置项，首次启动会自动生成 `config.json`。
3. 双击 `start_console.bat` 启动控制台，浏览器将自动打开：
   ```text
   http://127.0.0.1:18888/
   ```

## 安全说明

- 本仓库已通过 `.gitignore` 排除 `accounts.json`、`config.json` 等包含真实邮箱、密码、API Key、代理密钥及取件 Token 的本地文件。
- 请勿将个人凭据提交到公共仓库。
