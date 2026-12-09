# 部署 Antigravity_MES 到 DOM Cloud

實際架構（實測後定案）：

```
Internet → nginx(443)
             ├── /static/  → public_html/public/static   （collectstatic 輸出）
             ├── /media/   → public_html/public/media → ../media
             └── /         → proxy_pass 127.0.0.1:8090 → gunicorn (systemd --user) → Django
```

**不要用 Phusion Passenger**：這台機器的 Passenger 不會啟動 App（即使 vhost 設好
`passenger_enabled` / `app_type` / `startup_file` / `app_root`，nginx 仍把請求當靜態檔，
`/var/run/passenger-instreg` 是空的）。官方 `python-django.yml` 樣板用
`django-admin startproject app .` 從零建專案，也不適用；請用 repo 根目錄的
`domcloud.sh`（nginx locations + gunicorn）。

現行站點：**https://minimes.osk.dom.my.id**，SSH `minimes@140.83.51.241`。

## 0. 日常更新（最常用）

本機改完 → commit → 一行指令：

```bash
cd /home/karo/Software/Antigravity_MES
./deploy-domcloud.sh
```

流程：本機 52 個測試 → push GitHub → SSH `git pull` → `pip install -r requirements.txt gunicorn`
→ `migrate --run-syncdb` → `collectstatic` → 寫 ffmpeg 路徑 → 重啟 `mes-gunicorn`
→ 公開網址健康檢查（`/` 與 `/accounts/login/` 都要 200）→ 失敗自動
`git reset --hard` 回上一版並重啟。

旗標：`--skip-tests`（跳測試）、`--no-push`（只部署目前 HEAD）、`--dry-run`。
**不需要**在 DomCloud 面板按 Deploy；面板那條路（重貼 `domcloud.sh` → Deploy）留作備援。

## 1. 前置

1. DOM Cloud 建站 → 設定 → **GitHub integration** 指向 `miniCloudMES/Antigravity_MES_en`
   （branch `main`），並啟用自動部署。
2. Python 版本用 `stable`（Django 5.2 需要 ≥ 3.10）。
3. 把 `domcloud.sh` 的內容貼進站點的 **Deploy Script**。

> ⚠ `source: clear` 會清空應用目錄。若沿用 SQLite，每次部署都會丟掉 `db.sqlite3`
> 與 `media/`。正式站請改用 DOM Cloud 的資料庫服務（見下方），並把 `media/`
> 放在 repo 之外。

## 2. 必要環境變數

這個專案**沒有 python-dotenv**，只讀真正的環境變數。存在伺服器的 `~/.mes.env`
（`chmod 600`，repo 外；`deploy-domcloud.sh` 會用它），需要重啟時
`systemctl --user restart mes-gunicorn`（或直接跑部署腳本）。

| 變數 | 必填 | 說明 |
|---|---|---|
| `DJANGO_SECRET_KEY` | ✅ | `openssl rand -hex 32` 產生的值 |
| `DJANGO_DEBUG` | ✅ | `false`（正式站絕不要 true） |
| `DJANGO_ALLOWED_HOSTS` | ✅ | `<你的站點網域>`（逗號分隔多個） |
| `DJANGO_CSRF_TRUSTED_ORIGINS` | ✅ | `https://<你的站點網域>`；**沒設登入 POST 會 403** |
| `DJANGO_USE_X_ACCEL` | ✅ | **`0`**（DOM Cloud 的 nginx 沒有 `/internal_media/`，用 X-Accel 會回空檔） |
| `DJANGO_LOG_LEVEL` | 選 | 預設 `INFO` |

### 資料庫（建議 PostgreSQL）

不設 `DJANGO_DB_ENGINE` 時用 SQLite（`BASE_DIR/db.sqlite3`）。

| 變數 | 範例 | 說明 |
|---|---|---|
| `DJANGO_DB_ENGINE` | `postgres` / `mysql` / 完整 dotted path | 留空 = SQLite |
| `DJANGO_DB_NAME` | `minimes` | 資料庫名 |
| `DJANGO_DB_USER` | `minimes` | 使用者 |
| `DJANGO_DB_PASSWORD` | `***` | 密碼 |
| `DJANGO_DB_HOST` | `127.0.0.1` | 主機 |
| `DJANGO_DB_PORT` | `5432` | 埠（可留空） |
| `DJANGO_DB_CONN_MAX_AGE` | `60` | 連線保留秒數 |

Driver 需另外安裝：

- PostgreSQL：`pip install "psycopg[binary]"`（純 wheel，不需編譯）
- MySQL：`pip install mysqlclient`（需要編譯環境；PyMySQL 需自行 `install_as_MySQLdb()`）

裝好後把 `pip install ...` 那行加進 `domcloud.sh` 的 commands，並在第一次部署時
用 `python manage.py migrate --run-syncdb` 建表。

## 3. media / 檔案

- 非 `DEBUG` 時 `urls.py` **不掛 `/media/`**，所以 `domcloud.sh` 會做
  `ln -sfn ../media public/media`，讓 nginx 從 root 直接出檔。
- 大量檔案（這個專案在本機約 379M）建議放 repo 外的固定路徑，部署後 symlink 回
  `media/`：`ln -sfn /home/<user>/data/media media`。
- FileLibrary 下載在 `DJANGO_USE_X_ACCEL=0` 時由 Django `FileResponse` 串流
  （功能等價，但大檔會佔住 gunicorn worker；串流模式對 Range 請求回 200 全文，不是 206）。

## 4. 第一次部署後的帳號

```bash
# DOM Cloud 的 SSH（Webmin → Terminal）
python manage.py createsuperuser --username=admin --email=admin@<domain>
python manage.py create_employee --username admin --emp-no EMP-001 --role admin \
    --dept GM-001 --dept-name "GM Room" --position GMR-001 --position-name "General Manager"
```

登入時輸入的是 **Employee ID（`EMP-001`）**，不是 Django 的 `admin`。
`create_employee` 不會建 User，也不會改密碼；密碼用 `manage.py changepassword` 設定。

## 5. 部署後檢查清單

0. 用 `./deploy-domcloud.sh` 部署時，前 5 項它會自動驗證（健康檢查失敗會自動回滾）。
1. `curl -I https://<domain>/` → 302/200
3. 登入頁 → 200；登入 POST → 200（403 = CSRF origin 沒設）
4. `/equipment/list/`、`/material/list/` → 200
5. **FileLibrary 下載必須有內容**（`Content-Length > 0`）——這是最容易漏的一項
6. `/media/equipment_images/...` 圖片 → 200（symlink 有沒有生效）

## 6. 已知限制

| 項目 | 說明 |
|---|---|
| 影片轉 720p | `ffmpeg` 由 `requirements.txt` 的 **`imageio-ffmpeg`**（aarch64 static build）提供；部署時會把絕對路徑寫進 `~/.mes.env` 的 `DJANGO_FFMPEG_BIN`，因為 systemd 服務的 PATH 看不到 pip 的 binaries 目錄。DomCloud 的 `dnf ffmpeg` feature 實測無效（`~/usr` 從未建立） |
| 部署時 site-packages 會被重置 | 每次 Deploy 的 `python stable` feature 會重建 pyenv Python（site-packages 清空），所以 `domcloud.sh` 的 `pip install -r requirements.txt gunicorn` 必須排在最前面，任何手動 `pip install` 的東西都要 pin 進 `requirements.txt`，否則下一次部署就消失 |
| 大檔播放 | 非 X-Accel 模式下 Django 串流回 200 全文（不是 206），可以播但拖動進度條體驗較差；`/media/` 由 nginx 出檔時才有真正的 Range 支援 |
| 大檔下載 | 走 Django 串流，吃應用行程；大量下載建議改回 nginx `internal` location |
| 閒置登出 | `SESSION_COOKIE_AGE=600`（10 分鐘），對外 demo 可改成 1800 |
| 部署 | gunicorn 由 `systemctl --user` 管理（`mes-gunicorn`）；`loginctl enable-linger` 必須開，否則登出後服務會停 |
