#!/bin/bash
set -e

APP_DIR="/opt/todo-app"
mkdir -p "$APP_DIR"
cd "$APP_DIR"

# Install Python & pip if missing (works across Amazon Linux 2023 and Ubuntu/Debian)
if command -v dnf >/dev/null 2>&1; then
  dnf update -y
  dnf install -y python3 python3-pip
elif command -v apt-get >/dev/null 2>&1; then
  apt-get update -y
  apt-get install -y python3 python3-pip
fi

cat <<'EOF' > requirements.txt
Flask==3.1.0
PyMySQL==1.1.1
EOF

pip3 install --break-system-packages -r requirements.txt || pip3 install -r requirements.txt

# Set your RDS values here (or pass via environment / AWS Secrets Manager / SSM)
cat <<'EOF' > /etc/systemd/system/todo.service
[Unit]
Description=Two-Tier Flask To-Do App
After=network.target

[Service]
Type=simple
WorkingDirectory=/opt/todo-app
Environment="DB_HOST=your-rds-endpoint.rds.amazonaws.com"
Environment="DB_PORT=3306"
Environment="DB_NAME=todo_db"
Environment="DB_USER=admin"
Environment="DB_PASSWORD=your-rds-password"
ExecStart=/usr/bin/python3 /opt/todo-app/app.py
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

cat <<'EOF' > app.py
import os
import urllib.request
import urllib.error
from flask import Flask, render_template_string, request, redirect, url_for
import pymysql
from pymysql.cursors import DictCursor

app = Flask(__name__)

DB_HOST = os.getenv("DB_HOST", "localhost")
DB_PORT = int(os.getenv("DB_PORT", "3306"))
DB_NAME = os.getenv("DB_NAME", "todo_db")
DB_USER = os.getenv("DB_USER", "admin")
DB_PASSWORD = os.getenv("DB_PASSWORD", "password")


def get_ec2_metadata():
    """Fetch instance ID, availability zone, and region via IMDSv2."""
    info = {
        "instance_id": os.getenv("INSTANCE_ID", "local-dev"),
        "az": os.getenv("AVAILABILITY_ZONE", "local-az"),
        "region": os.getenv("AWS_REGION", "local-region"),
    }
    try:
        token_req = urllib.request.Request(
            "http://169.254.169.254/latest/api/token",
            method="PUT",
            headers={"X-aws-ec2-metadata-token-ttl-seconds": "21600"},
        )
        with urllib.request.urlopen(token_req, timeout=1.5) as resp:
            token = resp.read().decode("utf-8")

        headers = {"X-aws-ec2-metadata-token": token}

        def fetch(path):
            req = urllib.request.Request(f"http://169.254.169.254/latest/meta-data/{path}", headers=headers)
            with urllib.request.urlopen(req, timeout=1.5) as r:
                return r.read().decode("utf-8").strip()

        info["instance_id"] = fetch("instance-id")
        info["az"] = fetch("placement/availability-zone")
        info["region"] = info["az"][:-1] if info["az"] else info["region"]
    except (urllib.error.URLError, TimeoutError, ValueError):
        pass
    return info


EC2_META = get_ec2_metadata()


def get_connection():
    return pymysql.connect(
        host=DB_HOST,
        port=DB_PORT,
        user=DB_USER,
        password=DB_PASSWORD,
        database=DB_NAME,
        cursorclass=DictCursor,
        autocommit=True,
    )


def init_db():
    conn = get_connection()
    try:
        with conn.cursor() as cursor:
            cursor.execute(
                """
                CREATE TABLE IF NOT EXISTS todos (
                    id INT AUTO_INCREMENT PRIMARY KEY,
                    title VARCHAR(255) NOT NULL,
                    completed BOOLEAN NOT NULL DEFAULT FALSE,
                    created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP
                )
                """
            )
    finally:
        conn.close()


HTML_TEMPLATE = """
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1.0" />
  <title>Two-Tier To-Do App (Flask + RDS)</title>
  <style>
    body { font-family: system-ui, sans-serif; max-width: 640px; margin: 40px auto; padding: 0 16px; background: #f8fafc; color: #0f172a; }
    h1 { margin-bottom: 8px; }
    .cards { display: grid; grid-template-columns: repeat(3, 1fr); gap: 8px; margin-bottom: 12px; }
    .card { background: #eef2ff; border: 1px solid #c7d2fe; border-radius: 6px; padding: 8px 10px; font-size: 0.85rem; }
    .card span { display: block; color: #475569; font-size: 0.75rem; }
    .meta { font-size: 0.85rem; color: #475569; margin-bottom: 20px; }
    form.add-form { display: flex; gap: 8px; margin-bottom: 24px; }
    input[type="text"] { flex: 1; padding: 10px 12px; border: 1px solid #cbd5e1; border-radius: 6px; font-size: 1rem; }
    button { padding: 10px 14px; border: none; border-radius: 6px; cursor: pointer; font-size: 0.95rem; }
    .btn-add { background: #2563eb; color: #fff; }
    .btn-del { background: #ef4444; color: #fff; padding: 6px 10px; font-size: 0.85rem; }
    ul { list-style: none; padding: 0; margin: 0; }
    li { display: flex; align-items: center; justify-content: space-between; background: #fff; padding: 12px; border: 1px solid #e2e8f0; border-radius: 6px; margin-bottom: 8px; }
    .left { display: flex; align-items: center; gap: 10px; }
    .done { text-decoration: line-through; color: #64748b; }
    .error { background: #fef2f2; color: #b91c1c; border: 1px solid #fecaca; padding: 12px; border-radius: 6px; margin-bottom: 16px; }
    .inline-form { display: inline; }
  </style>
</head>
<body>
  <h1>To-Do List</h1>

  <div class="cards">
    <div class="card"><span>Instance ID</span><strong>{{ ec2.instance_id }}</strong></div>
    <div class="card"><span>Availability Zone</span><strong>{{ ec2.az }}</strong></div>
    <div class="card"><span>Region</span><strong>{{ ec2.region }}</strong></div>
  </div>

  <div class="meta">Tier 1: EC2 Flask &bull; Tier 2: RDS (<code>{{ db_host }}</code> / <code>{{ db_name }}</code>)</div>

  {% if error %}
    <div class="error"><strong>Database error:</strong> {{ error }}</div>
  {% endif %}

  <form class="add-form" method="POST" action="{{ url_for('add_todo') }}">
    <input type="text" name="title" placeholder="Add a new task..." required />
    <button class="btn-add" type="submit">Add</button>
  </form>

  <ul>
    {% for todo in todos %}
      <li>
        <div class="left">
          <form class="inline-form" method="POST" action="{{ url_for('toggle_todo', todo_id=todo.id) }}">
            <input type="checkbox" onchange="this.form.submit()" {% if todo.completed %}checked{% endif %} />
          </form>
          <span class="{% if todo.completed %}done{% endif %}">{{ todo.title }}</span>
        </div>
        <form class="inline-form" method="POST" action="{{ url_for('delete_todo', todo_id=todo.id) }}">
          <button class="btn-del" type="submit">Delete</button>
        </form>
      </li>
    {% else %}
      <li><span>No tasks yet. Add one above.</span></li>
    {% endfor %}
  </ul>
</body>
</html>
"""


@app.route("/", methods=["GET"])
def index():
    error = None
    todos = []
    try:
        init_db()
        conn = get_connection()
        try:
            with conn.cursor() as cursor:
                cursor.execute("SELECT id, title, completed FROM todos ORDER BY id DESC")
                todos = cursor.fetchall()
        finally:
            conn.close()
    except Exception as exc:
        error = str(exc)

    return render_template_string(
        HTML_TEMPLATE,
        todos=todos,
        error=error,
        ec2=EC2_META,
        db_host=DB_HOST,
        db_name=DB_NAME,
    )


@app.route("/add", methods=["POST"])
def add_todo():
    title = (request.form.get("title") or "").strip()
    if title:
        conn = get_connection()
        try:
            with conn.cursor() as cursor:
                cursor.execute("INSERT INTO todos (title, completed) VALUES (%s, %s)", (title, False))
        finally:
            conn.close()
    return redirect(url_for("index"))


@app.route("/toggle/<int:todo_id>", methods=["POST"])
def toggle_todo(todo_id):
    conn = get_connection()
    try:
        with conn.cursor() as cursor:
            cursor.execute("UPDATE todos SET completed = NOT completed WHERE id = %s", (todo_id,))
    finally:
        conn.close()
    return redirect(url_for("index"))


@app.route("/delete/<int:todo_id>", methods=["POST"])
def delete_todo(todo_id):
    conn = get_connection()
    try:
        with conn.cursor() as cursor:
            cursor.execute("DELETE FROM todos WHERE id = %s", (todo_id,))
    finally:
        conn.close()
    return redirect(url_for("index"))


if __name__ == "__main__":
    app.run(host="0.0.0.0", port=5000, debug=False)
EOF

systemctl daemon-reload
systemctl enable --now todo.service
