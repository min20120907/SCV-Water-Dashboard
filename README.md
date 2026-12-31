# SCV Water Dashboard

SCV（Sea-Cycle-Valve）智慧用水監控系統的前端儀表板。以 Flutter 開發，一份程式碼支援 Web、Android、Windows、Linux（iOS/macOS 專案目錄存在，但 CI 目前未建置）。

線上版：<https://scv.shipaicraft.com/>

## 功能

- **儀表板**：即時讀值、用水歷史圖表（fl_chart）、感測器監控卡片
- **場域管理**：場域與裝置清單、範本選擇、感測器清單
- **事後分析（警示與優化）**：AI 分析用水模式、警示與節水建議
- **新增裝置（AI 引導）**：輸入感測器型號由 AI 辨識欄位結構（schema）、產生硬體配線指南、SSH 自動部署驅動到 Raspberry Pi
- **新增場域**：手動或以 GPT 產生場域敘述
- **Prophet 預報**：選擇裝置與欄位、預報長度（24 小時／72 小時／7 天），顯示歷史＋預報曲線與信賴區間、預測平均／最高／最低
- **AI 助理**：以本機 LLM（llama-swap）回答節水與裝置問題

介面語言為繁體中文（專有名詞如 Prophet、AI、感測器型號保留英文）。

## 架構

```
┌────────────────────┐      ┌──────────────────┐
│  Dashboard (本 repo)│─────▶│  Cloud Firestore │  sensors / sites /
│  Flutter 多平台     │      │                  │  readings/{id}/stream
└──────┬──────┬──────┘      └────────▲─────────┘
       │      │                      │ 寫入讀值
       │      │             ┌────────┴─────────┐
       │      └────────────▶│  Raspberry Pi    │  感測器驅動
       │   deploy service   │  / Emulator      │
       ▼                    └──────────────────┘
┌──────────────┐  ┌────────────────┐  ┌──────────────────┐
│ Prophet 服務 │  │ Deploy 服務    │  │ AI (llama-swap)  │
│ 時間序列預報 │  │ SSH 部署/研究  │  │ OpenAI 相容 /v1  │
└──────────────┘  └────────────────┘  └──────────────────┘
       後端服務都在 SCV-Water-Services repo
```

- **Firestore** 是裝置、場域與讀值的唯一資料來源：
  - `sensors/{sensorId}` — 裝置註冊與欄位結構
  - `sites/{siteId}` — 場域
  - `readings/{deviceId}/stream/{readingId}` — 時間序列讀值（以 `timestamp` 排序查詢）
- **Prophet 服務**（`lib/prophet_service.dart`）：`POST /predict`，輸入聚合後的歷史讀值，回傳預報與信賴區間。
- **Deploy 服務**（`lib/deploy_service.dart`）：感測器研究、SSH 部署驅動到 Pi、硬體配線圖生成、裝置掃描。需要 API key（見下方設定）。
- **AI 助理**（`lib/gemini_service.dart`，名稱為歷史遺留）：呼叫 OpenAI 相容的 `/v1/chat/completions`。Web 版走同源相對路徑 `/v1/...`（由 `tool/serve_web.py` 或 Cloudflare tunnel 代理到 llama-swap）；桌面／mobile 預設直連 `http://127.0.0.1:8090`。

## 設定（--dart-define）

後端位址與金鑰在**建置時**以 `--dart-define` 注入，不寫死在程式碼裡：

| 參數 | 用途 | 預設值 |
|---|---|---|
| `SCV_PROPHET_BASE_URL` | Prophet 服務位址（不含結尾 `/`） | `http://localhost:8766` |
| `SCV_DEPLOY_BASE_URL` | Deploy 服務位址（不含結尾 `/`） | `http://localhost:8767` |
| `SCV_DEPLOY_API_KEY` | Deploy 服務 API key | 無（未設定時部署相關功能會明確報錯） |
| `SCV_AI_BASE_URL` | AI 服務位址覆寫（別名 `SCV_LLM_BASE`，優先序較高） | Web：同源；其他平台：`http://127.0.0.1:8090` |

> ⚠️ 注意：
> - 公開網站上的 `localhost` 指的是**訪客自己的電腦**，正式建置必須設定 Prophet/Deploy 位址，或以同源反向代理轉發。
> - `--dart-define` 注入的 key 仍可從發布的 Web/mobile build 中被取出。長期解法是加一層持有 key 並驗證使用者身分的 server-side proxy（見 issue #2）。舊 key 曾出現在 git 歷史中，後端必須輪替。

## 開發與建置

需求：Flutter SDK（Dart `^3.9.2`；CI 使用 Flutter 3.38.9）。

```bash
flutter pub get

# 執行（Web，含本機後端預設值）
flutter run -d chrome

# 執行（其他平台）
flutter run -d windows   # 或 linux / android 裝置

# 靜態檢查與測試
flutter analyze
flutter test

# 建置（以 Web 正式版為例，帶入後端設定）
flutter build web --release \
  --dart-define=SCV_PROPHET_BASE_URL=https://prophet.example.com \
  --dart-define=SCV_DEPLOY_BASE_URL=https://deploy.example.com \
  --dart-define=SCV_DEPLOY_API_KEY=<key>

flutter build apk --release       # Android
flutter build windows --release   # Windows
flutter build linux --release     # Linux
```

Web 版可用 repo 內的 `tool/serve_web.py` 服務 `build/web`（多執行緒，並送出 CanvasKit 需要的 COOP/COEP cross-origin isolation headers）：

```bash
python3 tool/serve_web.py --help
```

### 字型（Web tofu 問題）

CanvasKit 原本會在首次繪製後才從 Google Fonts 下載 Noto Sans TC 切片，導致中文先顯示為 tofu 方框。本 repo 因此內建子集字型 `assets/fonts/NotoSansTC-{Regular,Bold}.otf.b64`（base64 儲存，解碼後約 457KB＋468KB，涵蓋 `lib/` 內所有字元＋ASCII＋全形標點），啟動時以 FontLoader 在 `runApp` 前註冊、在 `web/index.html` preload、於 theme 的 `fontFamilyFallback` 引用，確保第一幀就有字。子集以外的字元（使用者輸入的名稱、AI 回覆、emoji）仍走引擎的即時下載 fallback。

新增 UI 中文字後若出現 tofu，重新產生子集（字元集 = `lib/*.dart` 全部非 ASCII 字元＋ASCII＋CJK 標點＋全形）：

```bash
python3 -m fontTools.subset NotoSansCJKtc-Regular.otf \
  --text-file=<charset> --output-file=/tmp/NotoSansTC-Regular.otf \
  --layout-features='*' --name-IDs='*'
base64 -w 76 /tmp/NotoSansTC-Regular.otf > assets/fonts/NotoSansTC-Regular.otf.b64
# Bold 同理；完整字型：https://github.com/notofonts/noto-cjk（SIL OFL 1.1，授權見 assets/fonts/OFL.txt）
```

## CI

`.github/workflows/main.yml`：push / PR 到 `main` 時以 Flutter 3.38.9 建置 Web、Windows、Linux、Android 四平台並上傳 artifact（保留 14 天）。純 CI，不部署、不發 Release。CI 目前不跑 `flutter analyze` / `flutter test`，送 PR 前請在本機跑。

## Firestore 索引與規則

- `firestore.indexes.json`：`stream` collection group 以 `timestamp` 降冪查詢所需的索引。部署：

  ```bash
  firebase deploy --only firestore:indexes
  ```

  索引未建立前，前端查詢會自動 fallback 為無排序＋前端排序，不會把原始錯誤顯示給使用者，但圖表資料正確性以建立索引為準。

- `firestore.rules`：⚠️ **草案，尚未部署，不要直接部署。** 規則要求 Firebase Auth 登入，但目前 App 沒有登入功能，直接部署會擋掉所有 client 存取。部署前必須先加上 Firebase Auth（App 與裝置/模擬器寫入端），或有意識地放寬規則並理解風險。細節見檔案開頭註解。

## 專案結構

```
lib/
  main.dart                  儀表板、場域管理、事後分析、新增、個人設定分頁
  prophet_page.dart          Prophet 預報頁面
  prophet_service.dart       Prophet 服務 client
  add_device_page.dart       新增裝置（AI 引導、部署）
  add_site_page.dart         新增場域
  deploy_service.dart        Deploy 服務 client
  gemini_service.dart        AI 助理 client（llama-swap）
  hardware_diagram_page.dart 硬體配線指南
  firebase_options.dart      Firebase 設定（flutterfire 產生）
test/
  widget_test.dart           模型解析與 smoke test
  prophet_page_test.dart     Prophet 頁面邏輯測試
web/                         Web 入口、CanvasKit（本機 serve）、字型 preload
assets/fonts/                Noto Sans TC 子集字型
tool/serve_web.py            Web 靜態伺服器（COOP/COEP）
firestore.indexes.json       Firestore 索引定義
firestore.rules              Firestore 規則草案（勿直接部署，見上）
```

## 相關 Repo

- [SCV-Water-Services](https://github.com/min20120907/SCV-Water-Services) — Prophet 預報、Deploy 部署、Pi 感測器驅動、digital twin 後端
- [SCV-Water-Emulator](https://github.com/min20120907/SCV-Water-Emulator) — 感測器模擬器（寫入模擬讀值到 Firestore）
- [scv.github.io](https://github.com/min20120907/scv.github.io) — 專案官網

## 已知限制

- App 尚無 Firebase Auth；Firestore 存取控制不在本 repo 的可部署狀態（見上方 rules 警告）。
- Android release 目前使用 debug 簽章，無法直接上架。
- 部署功能需要 build 時注入 `SCV_DEPLOY_API_KEY`，且 key 可從 build 產物取出（見設定一節）。
- Prophet 後端未設定或無法連線時，預報頁會顯示錯誤與重試，不會崩潰；歷史資料太少時預報品質有限，頁面會提示。
- `lib/main.dart` 檔案較大（約 4,600 行），拆分是待辦事項。
