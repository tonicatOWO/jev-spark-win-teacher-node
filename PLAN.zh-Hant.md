# Windows RTX 5060 六分類教師：部署與驗收計畫

## 1. 人員、範圍與版本

- **機主／管理者**：同意 Windows 依賴安裝、下載、8GB GPU 使用、服務時段和向這台主機傳送的資料；控管 Docker、Tailscale 與有效 grants；必要時在本機停止服務。只在安裝階段用提升權限的 PowerShell。配置和操作用已獲機主授權的正常使用者；可操作 Docker 的帳號視同具高權限。
- **控制端**：只持有指定 worker 的 HTTPS 權限，負責核准檔雜湊、盲測、逐筆 dispatch、SQLite 保存與讀取診斷。每次執行前由機主確認指定輸入、worker、模型 digest、時間及時區；`--owner-confirmed` 是操作人確認已獲同意，並非簽章或排程服務。沒有遠端 Docker daemon、socket、主機管理或 SSH 操作入口。
- **模型**：主要固定 `qwen3:8b` / `Q4_K_M`，僅在機主明確核准後改選 `qwen3.5:4b`（另核對 digest，重跑全部驗收）。每次使用 4096 context、單一推論、停用 thinking、無自動 CPU 或模型 fallback。GPU 跑模型；CPU 處理容器、HTTP、分詞與資料準備。CPU 仍會有使用量；8GB 顯存還須留給 Windows、桌面及其他應用，實際 offload 以測試為準。4B 通常較省 VRAM，但須獨立確認分類品質。
- **版本紀錄**：機主從可信官方發行資料核對 Docker Hub 的 `ollama/ollama:<版本>@sha256:<digest>` 和 `python:<版本>-slim@sha256:<digest>`（Python 3.12+），另記 Ollama `/api/version` 的精確版本。核准 Ollama 登錄端所選模型 tag **完整 manifest SHA-256**（64 個小寫十六進位，不用 CLI 所列短 ID、GGUF blob digest 或映像 digest）。版本與 digest 都是必要輸入；專案不猜測遠端現行值。將兩個 image ref、Ollama 版本、模型、完整模型 digest、API 版本 `1`、程式檔版本／雜湊及驗收結果保存在機主核准紀錄。若 tag 改成不同內容，setup 不會啟用 proxy；請停下核對，勿改成接受新 digest 後跳過驗收。

## 2. 機主快速啟動

1. 使用機主核准位置存放這個完整資料夾（包含 `Dockerfile`、`.dockerignore` 和 UTF-8 合成資料）。Windows 需要可用的 WSL2、NVIDIA Windows 驅動程式、可呼叫的 `nvidia-smi.exe`、Docker Desktop WSL2 Linux 後端、Docker Engine 28+、Compose 2.30+。機主先依 Windows 與 NVIDIA 正常流程準備 WSL2 和驅動；bootstrap 不改 Windows features、群組、執行原則、防火牆、憑證或安全軟體。確認沒有程式占用 `127.0.0.1:11449`，也沒有舊 Serve/Funnel/其他轉送指向它。
2. 如缺 Docker Desktop／Tailscale，由機主開啟**提升權限**的 PowerShell，執行下方安裝命令並在提示時輸入 `INSTALL` 才繼續。使用 `winget` 官方來源精確 ID `Docker.DockerDesktop`、`Tailscale.Tailscale`，接受條款前先閱讀；已有套件不主動升級。安裝程式可能啟動服務或要求重新開機。腳本不安排重開機；依提示手動重開／重登入後，用相同命令補齊未完成的項目。若封裝器回報非零碼，先看輸出（含可能需重開機），再重跑。沒有自動 Tailscale 登入、裝置標籤或政策變更。

   ```powershell
   .\Bootstrap-Teacher.ps1 -InstallDependencies
   ```

3. 機主啟動 Docker Desktop，啟用其 WSL2 Linux 後端並等到引擎可用。用新的正常 PowerShell 操作。下列變數須換成機主已核准的實值；先不發布、不送正式資料。

   ```powershell
   $model = 'qwen3:8b'  # 改用 qwen3.5:4b 時也須換成該模型的核准 digest
   $ollama = 'ollama/ollama:<版本>@sha256:<完整映像digest>'
   $python = 'python:<版本>-slim@sha256:<完整映像digest>'
   $digest = '<完整模型manifest-digest>'
   $version = '<精確Ollama版本>'
   .\Teacher-Docker.ps1 preflight
   .\Bootstrap-Teacher.ps1 -Configure -Model $model -OllamaImage $ollama -PythonImage $python `
     -ModelDigest $digest -OllamaVersion $version
   .\Teacher-Docker.ps1 smoke -Model $model
   .\Teacher-Docker.ps1 status
   ```

   `setup`（也可直接呼叫 `Teacher-Docker.ps1 setup`）先停舊 proxy，拉 pin 住的映像與指定模型，在沒有發佈 host port 的一次性容器驗證 manifest digest、主要模型量化與精確版本，再啟動 loopback proxy。任何 pin 不符就停在失敗階段；named volume 保留，可核對後重跑。已發布節點要先撤掉專用 Serve listener，才重建或改模型。六筆獨立繁中合成 sanity 逐筆比對標籤、case_id、模型與 digest。

## 3. API、隔離與 GPU 驗證

- `GET /health` 檢查版本及本機模型 pin；回 `status`、`api_version`、`model`、`model_digest`、`ollama_version`。這一步不載入模型。`GET /diagnostics` 額外提供 uptime、推論忙碌狀態、GPU state／size／size_vram、累計結果／固定錯誤碼、最後一次請求延遲毫秒；重啟後計數重置。診斷無原文、case ID、秘密、主機清單或全量日誌。
- `POST /classify` 接受 UTF-8 JSON `{"case_id":"example-01","text":"…"}`，只有這兩欄；ID 1–128 個 ASCII 字母、數字或 `._:-`，文字非空白且最多 3600 UTF-8 bytes，JSON 最多 24 KiB。成功回 `case_id`、`label`、`model`、`model_digest`、`api_version`，只允許 `engineering`、`politics`、`fanfiction`、`other_out_of_scope`、`mixed`、`unclear`。不支援上游管理路徑。忙碌 `429`、pin／GPU 不符 `503`、推論逾時 `504`、上游或輸出錯誤 `502`。
- 若模型未載入，proxy 先送不含使用者文字的暖機，再以 Ollama `/api/ps` 檢查只載入核准 digest，且 `size_vram == size > 0`。不符就不送原文給推論；回傳前再查一次。請在 smoke 後立即查 `/diagnostics`，應為 `gpu.state: full` 且兩個 bytes 值相同。十分鐘未使用可能卸載，遠端可在機主允許時用合成題暖機。若顯存不足，機主用 `nvidia-smi.exe` 查背景負載，視情況調整使用時段或核准 4B 並重驗。
- 專案只有 `jev-spark-win-teacher-node` 專用模型 volume，proxy code 打包進映像。沒有 host bind、家目錄、Docker socket、特權容器或 Ollama host port；只綁 `127.0.0.1:11449`，關閉 Ollama cloud 及容器 Docker logging。Docker bridge 不是出站防火牆；本機帳號能存取 loopback，Docker 管理員能直接操作容器；這兩者不由 tailnet grant 隔離。

## 4. 只對指定 Tailnet caller 發布

機主先自行登入 Tailscale、確認 MagicDNS／HTTPS，再在 tailnet 政策配置**只屬於指定 caller 節點與 worker 節點**的身分；如用標籤，各標籤僅套在指定節點，`tagOwners` 只給機主控制的身分。Grant 示意：

```json
{"src":["tag:jev-teacher-caller"],"dst":["tag:jev-teacher-worker"],"ip":["tcp:8443"]}
```

政策是加成的，確認沒有舊 allow-all、萬用字元、群組或其他 ACL/grant 也放行此節點與 port。先用 tailnet 政策測試指定來源允許、其他來源拒絕。既有節點加標籤可能改變身分；若不能證實授權已限制，就保持 loopback。

```powershell
.\Teacher-Docker.ps1 publish -Model $model   # 只檢查六題及 Serve/Funnel 狀態
# 只有機主確認有效 grants，而且 8443 沒有既有 Serve/Funnel listener 後才執行：
tailscale.exe serve --bg --https=8443 http://127.0.0.1:11449
tailscale.exe serve status
```

不用 public Funnel、不做全域 reset。從指定 caller 驗證 HTTPS `/health` 和 `/diagnostics`；從不應獲准的測試來源驗證無法連線。用 DNS 全名和正常 TLS 驗證，不以 IP、代理或略過憑證驗證代替。`publish` 不嘗試替機主驗證全域政策，也不開 listener。

## 5. 控制端、120 題盲測閘門、正式批次

控制端用 Python 3.12+ 標準函式庫。使用有 IANA 時區資料的環境（例如 Linux）；窗口以機主所在地為準。JSONL 一列一筆，無 BOM；先在控制端由核准者對整份**原始 bytes**算 SHA-256，將 hash 及 worker/model pins 與操作時段一起確認。資料留在控制端，只有當下那筆透過 HTTPS 傳出。以下為 Bash 範式，日期與所有 placeholder 都應換成曾確認的值：

```bash
worker=(--url 'https://<節點完整DNS>:8443' --model 'qwen3:8b' --digest "$MODEL_DIGEST" --ollama-version "$OLLAMA_VERSION")
python3 -B controller.py status "${worker[@]}"
sha256sum blind-requests.jsonl  # 核對核准人另行提供的值，不用重新核准現場改過的檔
python3 -B controller.py run "${worker[@]}" --input blind-requests.jsonl \
  --input-sha256 "$APPROVED_SHA256" --db blind.sqlite3 \
  --zone Asia/Taipei --start 'YYYY-MM-DDT22:30:00+08:00' \
  --end 'YYYY-MM-DDT02:00:00+08:00' --owner-confirmed  # end 日期為次日
```

1. **先做盲測，未通過不送正式資料。** 獨立出題/標註者新寫 120 筆繁中合成項目，每類 20 筆，含有明確類別的近界題（技術題材翻譯、政治情境之工程、同人 vs 原創、真正 mixed、資訊不足等）。排除 smoke、訓練與既有評估題及其改寫／重複。由獨立審核者先仲裁並封存 `case_id,label` 答案，隨機打散請求，只把 `case_id,text` 交給控制端；把輸入與答案 hash 分開保存。從 0 開始使用專用 `blind.sqlite3`；API/運行故障停發並恢復同一版本，不因模型結果補題或挑題。
2. 盲測項目全數完成後才開答案，按 ID 對齊 SQLite 的 `results(case_id,label)`，計算 6×6 混淆矩陣、整體正確率、逐類 recall，完整記錄錯題及版本。**預設 gate：至少 108/120 正確且每類至少 16/20、無模型 digest 漂移及未解決的 GPU/API 故障。** 機主與資料核准者可在出題前確認更嚴標準，不能看結果後放寬。未通過就暫停；修改模型／策略後改用另一份全新 120 題重新驗收。120 題可能需要多個已授權窗口。

   ```bash
   python3 -B score_blind.py --db blind.sqlite3 --key blind-key.csv --key-sha256 "$SEALED_KEY_SHA256"
   ```

   評分程式驗證答案 hash、20×6 分布及完整 ID 對齊。它只判定分數門檻；機主另核對 pins 與運行記錄後才簽核。
3. 通過後，正式檔另做資料與雜湊核准，用新的 checkpoint 檔與同一已驗收版本重跑上述命令。每個窗口最多 3.5 小時、不可跨所在地每日 02:00，可於 02:00 結束。`--start`/`--end` 需要正確日期與數值 offset；確認雙方時鐘。控制器在距結束不足 210 秒（195 秒客戶端逾時＋15 秒餘裕）時停發，連線後送原文前再檢查；排程是控制端承諾，不是 worker 的遠端停機保證。
4. 每筆成功才寫入並 commit SQLite；失敗、逾時、版本變更、資料錯誤或窗口到閾值就暫停，不自動補送。機主確認新窗口後，用**同一檔案/hash 與 DB**重跑，已 commit 的 ID 會略過。請求已送但未 commit（中斷或斷線）可能重做該筆純推論，不保證傳輸恰好一次。每個 DB 綁定 worker、輸入雜湊與版本；保護 DB 與備份，內含 ID 和標籤但無文本。可用 SQLite 查詢 `SELECT case_id,label FROM results ORDER BY case_id;` 匯出；正式答案不與盲測 DB 混用。

## 6. 診斷、停止與復原

- 先在 caller 用 `controller.py status` 查相同 pins；`unloaded` 是閒置狀態，`partial`/`unexpected_model`/`pin_mismatch` 或不一致版本要停批次。`429` 查單工是否仍忙，`504` 查 VRAM、熱節流或桌面負載。收到 TLS 或連線錯誤時由機主查 DNS、Serve 及 grants，勿把服務改成公網。只在核准窗口發合成請求；狀態查詢不送原文。
- 深查由機主在本機執行 `Teacher-Docker.ps1 status`、`nvidia-smi.exe`，或 `docker.exe --context desktop-linux compose --project-name jev-spark-win-teacher-node -f .\compose.yaml ps -a` / `stats --no-stream`。可在 Docker Desktop 的 Troubleshoot 查看本機診斷及日誌；預設容器 stdout/stderr 不持久儲存。若需容器詳細日誌，機主先撤 Serve、隔離正式資料，再於本機暫時更換 logging driver 以**僅合成題**重現，檢查內容後還原並重建；不要上傳診斷包、原文或含憑證的輸出。沒有對外 log 或主機狀態轉發。
- 停止時先停止控制端 dispatch；若已發布，機主從 `tailscale.exe serve status` 確認 `8443` 是本 worker 專用 listener，再執行 `tailscale.exe serve --https=8443 off`。若該 port 已混用，先釐清路由，不做 reset。然後執行 `./Teacher-Docker.ps1 stop`，只 down 本 Compose project、保留 named volume，其他容器及連線不動。復原時用同樣 pins 重新 setup、跑 smoke，再由機主確認 grants 後重啟專用 Serve；確認新時段後才 resume。刪模型 volume 須另獲同意。
