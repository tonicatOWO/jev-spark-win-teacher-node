# Windows Docker 六分類教師節點

完整部署、驗收、發布、批次與復原步驟見 [PLAN.zh-Hant.md](PLAN.zh-Hant.md)，架構說明見 [ARCHITECTURE.zh-Hant.md](ARCHITECTURE.zh-Hant.md)。此 repo 只包含 Docker Desktop + WSL2 + Tailscale 路徑；Windows Sandbox 是另一條路徑，不在這裡。

## 快速下載

在 Windows PowerShell 執行這段，會把 repo 下載到 `$HOME\jev-spark-win-teacher-node` 並執行 `preflight`：

```powershell
curl.exe -fsSL https://raw.githubusercontent.com/tonicatOWO/jev-spark-win-teacher-node/main/Quick-Start.ps1 -o "$env:TEMP\jev-teacher-quick-start.ps1"; powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$env:TEMP\jev-teacher-quick-start.ps1"
```

第一次在乾淨的 Windows 上執行時，若還沒安裝 Docker Desktop，`Quick-Start.ps1` 會下載完檔案、印出安裝指令並自動跳過 `preflight`。若只想下載檔案、先不跑 `preflight`：

```powershell
curl.exe -fsSL https://raw.githubusercontent.com/tonicatOWO/jev-spark-win-teacher-node/main/Quick-Start.ps1 -o "$env:TEMP\jev-teacher-quick-start.ps1"; powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$env:TEMP\jev-teacher-quick-start.ps1" -SkipPreflight
```

也可以在 cmd 或 PowerShell 直接執行（預設下載到相同位置並跑 `preflight`）：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "irm https://raw.githubusercontent.com/tonicatOWO/jev-spark-win-teacher-node/main/Quick-Start.ps1 | iex"
```

## 後續步驟

```powershell
# 1. 先讀 PLAN.zh-Hant.md；已有依賴可跳過安裝。
Set-Location "$HOME\jev-spark-win-teacher-node"
.\Bootstrap-Teacher.ps1

# 2. 機主在提升權限的 PowerShell 明確同意後才執行：
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Bootstrap-Teacher.ps1 -InstallDependencies

# 3. 另開一般 PowerShell，啟動 Docker Desktop 後：
.\Teacher-Docker.ps1 preflight
```

依計畫填入已核對的版本與 digest，完成配置後執行 `smoke`、`status` 與 `publish` 檢查（`publish` 會先跑合成 smoke，不會開 Tailnet listener）。Tailnet 發布由機主另行操作。
