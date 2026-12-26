# Windows 教師節點：目前架構與配置腳本運作原理

```mermaid
flowchart LR
    subgraph CTRL["控制端：你的 Linux 電腦"]
        CB["controller.py：核准 SHA-256、時段、逐筆派送"]
        DB[("SQLite：已 commit 的 case_id 與標籤")]
        SC["score_blind.py：120 題盲測門檻"]
        CB --- DB
        DB --- SC
    end
    subgraph OWNER["機主"]
        PS["Bootstrap-Teacher.ps1 / Teacher-Docker.ps1"]
        TA["Tailscale 登入、有效 grants、手動 Serve"]
    end
    subgraph WIN["Windows 筆電：RTX 5060 Laptop / 8GB VRAM"]
        SERVE["Tailscale Serve：私有 HTTPS 8443"]
        subgraph DOCK["Docker Desktop：WSL2 Linux 後端，單一 Compose 專案"]
            PXY["proxy：127.0.0.1:11449<br/>health / classify / diagnostics"]
            OLL["ollama：gpus all，4096 context，單並發"]
            VOL[("named volume：models")]
            PXY -->|"HTTP 11434"| OLL
            OLL --- VOL
        end
        PRIV["機主個人檔案：未掛載"]
    end
    PS -->|"preflight / setup / smoke / status / stop"| DOCK
    PS --> TA
    TA --> SERVE
    CB -->|"HTTPS 8443，一次一筆"| SERVE
    SERVE -->|"本機 loopback 轉送"| PXY
    PXY -->|"六類標籤 + 版本 pin"| CB
    DOCK -.->|"隔離邊界"| PRIV
```

## 配置腳本運作原理

```mermaid
sequenceDiagram
    participant O as 機主
    participant B as Bootstrap-Teacher.ps1
    participant T as Teacher-Docker.ps1
    participant D as Docker Compose
    participant V as proxy verify-pin / health
    participant L as Ollama 容器
    O->>B: 提升權限 PowerShell -InstallDependencies，輸入 INSTALL
    B->>B: 檢查系統管理員與 winget ID
    B->>D: winget 安裝 Docker.DockerDesktop、Tailscale.Tailscale
    Note over B,O: 已安裝則不升級；需要重開機就由機主手動重開並重跑
    O->>T: 正常 PowerShell preflight
    T->>D: 核對 desktop-linux pipe、WSL2、Engine 28+、Compose 2.30+、nvidia-smi
    O->>B: -Configure 附核准的 model、digest、image pins、Ollama 版本
    B->>T: 轉呼叫 setup
    T->>T: 驗證 image ref 含 sha256、模型 64 碼 digest、版本格式
    T->>D: stop proxy → pull ollama → build proxy → up ollama
    T->>L: ollama pull 指定模型
    T->>V: 一次性容器 verify-pin：版本、manifest digest、Q4_K_M
    V-->>T: pin 相符才繼續
    T->>D: up proxy，只綁 127.0.0.1:11449
    T->>V: GET /health 比對模型、digest、版本
    O->>T: smoke
    T->>V: 六筆繁中合成題逐筆 POST /classify
    V->>L: /api/ps 確認完整 GPU 駐留後才送原文
    Note over O,V: 之後 publish 只做唯讀檢查；真正 Serve 由機主確認 grants 後手動開啟
```

## 單筆推論、監控與續跑

```mermaid
sequenceDiagram
    participant C as controller.py
    participant S as Tailscale Serve
    participant P as proxy.py
    participant L as Ollama GPU
    participant DB as SQLite
    C->>C: 核對輸入 SHA-256、時段 ≤3.5h、不跨 02:00、距結束 >210s
    C->>S: GET /health 或 /diagnostics
    S->>P: 轉送入容器
    P->>L: /api/version、/api/tags、/api/ps
    P-->>C: 版本、模型 digest、GPU state、計數、延遲、錯誤碼
    C->>S: POST /classify，單筆 case_id + text
    S->>P: 轉送入容器
    P->>L: 驗 pin；未載入則以空 prompt 暖機
    P->>L: /api/ps 檢查 size_vram == size > 0
    alt 完整駐留 GPU
        P->>L: /api/chat，4096 context、think=false、JSON schema
        L-->>P: 六類標籤
        P->>L: 回傳前再查 /api/ps
        P-->>C: 200 + label + model + digest
        C->>DB: 成功才 commit 該 case_id
    else 部分或 CPU 載入、pin 不符、逾時
        P-->>C: 503 / 504 / 502 固定錯誤碼，不送原文推論
        C->>C: 暫停派送，保留已 commit 進度
    end
```

**重點不變數：** 安裝和設定分開、所有版本與模型摘要由機主核准、proxy 每次確認完整 GPU 駐留才分類、遠端只有 `/health`、`/classify`、`/diagnostics`，沒有 Docker daemon 或主機管理入口；`stop` 只停本專案 Compose 並保留 `models` volume。
