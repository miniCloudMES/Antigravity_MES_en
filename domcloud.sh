# domcloud.sh — Antigravity_MES 部署到 DOM Cloud（nginx → gunicorn，實測可用的版本）
#
# 為什麼不用 Passenger：本站 vhost 即使設好 passenger_enabled / app_type / startup_file /
# app_root，nginx 仍把請求當靜態檔處理（403 directory index forbidden）；整台機器的
# /var/run/passenger-instreg 是空的、passenger-status 回 "Passenger doesn't seem to be
# running" → 這台機器的 Passenger 不會啟動 App。改用 nginx proxy_pass → gunicorn。
#
# 架構：Internet → nginx(443) → 127.0.0.1:8090 gunicorn → Django
#       /static/ 與 /media/ 由 nginx 直接從 public_html/public 出檔
#
# 前置（一次性）：loginctl enable-linger $USER（這台已開），讓 systemd --user 在沒有
# SSH 連線時仍活著；deploy/mes-gunicorn.service 由下面 commands 安裝並啟動。
#
# 其他與官方樣板的差異：
#   1. 專案 package 是 miniMES（不是 app）
#   2. 依賴走 requirements.txt（外加 gunicorn）
#   3. migrations/ 被 gitignore → 必須 migrate --run-syncdb，否則資料表不會建
#   4. FileLibrary 下載要 DJANGO_USE_X_ACCEL=0，改由 Django 串流
#      （DOM Cloud 的 nginx 沒有 /internal_media/ internal location，預設回空檔）
#   5. /media/ 在非 DEBUG 不經 Django → symlink 進 nginx root
#
# 敏感設定不放這裡：~/.mes.env（600，repo 外）。CLI 與 gunicorn 都讀它。

features:
  - python stable          # Django 5.2 需要 Python >= 3.10
  # 影片轉 720p 的 ffmpeg 由 requirements.txt 的 imageio-ffmpeg 提供（aarch64 static build）。
  # DomCloud 的 `dnf ffmpeg` feature 在這台實測沒作用（~/usr 從未建立），已棄用。

nginx:
  root: public_html/public
  locations:
    # 靜態檔（collectstatic 輸出）與上傳檔直接由 nginx 出
    - match: /static/
      root: public_html/public
    - match: /media/
      root: public_html/public
    # 其餘全部交給 gunicorn（Django）
    - match: /
      proxy_pass: http://127.0.0.1:8090

commands:
  # -1) 先更新程式碼：DOM Cloud 的 Deploy 只會跑指令，不會自動 git pull
  - git pull --ff-only

  # 0) 載入 ~/.mes.env（SECRET_KEY / DEBUG / HOSTS / CSRF / USE_X_ACCEL / STATIC_ROOT / PROXY_HEADERS）
  - if [ -f "$HOME/.mes.env" ]; then set -a; . "$HOME/.mes.env"; set +a; fi

  # 1) 依賴（gunicorn 是 PaaS 上的應用伺服器）
  - pip install -r requirements.txt gunicorn

  # 1b) 把 ffmpeg 絕對路徑寫進 ~/.mes.env（systemd 的 PATH 看不到 pip 的 binaries 目錄；
  #     pin 在 requirements.txt 的是 imageio-ffmpeg）
  - P=$(python -c "import imageio_ffmpeg;print(imageio_ffmpeg.get_ffmpeg_exe())" 2>/dev/null || true); if [ -n "$P" ]; then grep -v "^DJANGO_FFMPEG_BIN=" ~/.mes.env > ~/.mes.env.tmp; echo DJANGO_FFMPEG_BIN=$P >> ~/.mes.env.tmp; mv ~/.mes.env.tmp ~/.mes.env; chmod 600 ~/.mes.env; fi

  # 2) 靜態檔輸出到 nginx root（DJANGO_STATIC_ROOT 由 ~/.mes.env 指定）
  - mkdir -p public/static
  - python manage.py collectstatic --noinput

  # 3) /media/ 由 nginx 從 root 出檔（equipment/product 圖片、FileLibrary 實體檔）
  - ln -sfn ../media public/media

  # 4) 資料庫：migrations/ 被 gitignore → run-syncdb 才會建立各 app 的資料表
  - python manage.py migrate --run-syncdb

  # 5) gunicorn 以 systemd --user 常駐（安裝 + 啟用 + 重啟）
  - mkdir -p ~/.config/systemd/user
  - cp -f deploy/mes-gunicorn.service ~/.config/systemd/user/mes-gunicorn.service
  - systemctl --user daemon-reload
  - systemctl --user enable mes-gunicorn
  - systemctl --user restart mes-gunicorn

  # 6) 第一次部署才需要的帳號建立（$PASSWORD 由 DOM Cloud 注入）
  #    登入欄位比對 Employee.emp_no，所以一定要 create_employee 綁定
  # - DJANGO_SUPERUSER_PASSWORD=$PASSWORD python manage.py createsuperuser --username=admin --email=admin@$DOMAIN --noinput
  # - python manage.py create_employee --username admin --emp-no EMP-001 --role admin --dept GM-001 --dept-name "GM Room" --position GMR-001 --position-name "General Manager"
