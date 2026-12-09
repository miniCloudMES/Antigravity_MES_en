"""Passenger WSGI entry point (DOM Cloud / any Passenger host).

Passenger imports this file to get ``application``. Two jobs:

1. Make ``~/public_html`` importable — Passenger runs from the app root, but a
   plain ``from miniMES.wsgi import application`` breaks when the document root
   is ``public/`` and the interpreter's cwd differs from the app root.
2. Load ``~/.mes.env`` (mode 600, outside the repo) into the process
   environment BEFORE Django settings are imported. This project has no
   python-dotenv and nginx ``env_var_list`` is a web-UI setting, so this keeps
   secrets out of git and out of the deploy script.

Copy is produced by ``domcloud.sh``: ``cp -f deploy/passenger_wsgi.py passenger_wsgi.py``
"""

import os
import sys

HOME = os.path.expanduser("~")
BASE_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if BASE_DIR not in sys.path:
    sys.path.insert(0, BASE_DIR)

ENV_FILE = os.environ.get("MES_ENV_FILE", os.path.join(HOME, ".mes.env"))
if os.path.exists(ENV_FILE):
    with open(ENV_FILE, encoding="utf-8") as fh:
        for raw in fh:
            line = raw.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            key, value = line.split("=", 1)
            os.environ.setdefault(key.strip(), value.strip())

from miniMES.wsgi import application  # noqa: E402,F401
