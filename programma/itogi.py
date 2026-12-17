"""Итоги разговора по тексту. Пишет Claude Code, если он стоит на этом Mac и в него вошли.

    python3 itogi.py --check                        - можно ли сейчас делать итоги (ответ в JSON)
    python3 itogi.py задание.txt текст.txt итоги.txt

Текст разговора при этом уходит в Claude. Без Claude Code тот же текст с заданием
программа кладёт в буфер обмена - его вставляют в любую нейросеть руками.
"""

import glob
import json
import os
import re
import signal
import subprocess
import sys
import tempfile

TIMEOUT_SEC = 15 * 60
MIN_WORDS = 30  # короче - подводить нечего


def find_claude():
    """Claude Code: отдельная установка или копия внутри приложения Claude (берём самую свежую)."""
    home = os.path.expanduser("~")
    bundled = glob.glob(os.path.join(home, "Library/Application Support/Claude/claude-code/*/*/claude.app/Contents/MacOS/claude"))

    def version(path):
        m = re.search(r"claude-code/([\d.]+)/", path)
        return tuple(int(x) for x in m.group(1).split(".") if x) if m else ()
    for c in [os.path.join(home, ".local/bin/claude"), "/opt/homebrew/bin/claude", "/usr/local/bin/claude",
              os.path.join(home, ".claude/local/claude"), *sorted(bundled, key=version, reverse=True)]:
        if os.path.isfile(c) and os.access(c, os.X_OK):
            return c
    return None


def check():
    """Вход проверяется командой auth status, без запроса к модели."""
    claude = find_claude()
    answer = {"ready": False, "need_login": False, "claude": claude, "message": ""}
    if not claude:
        answer["message"] = "Claude Code на этом Mac не найден"
        return answer
    try:
        r = subprocess.run([claude, "auth", "status", "--json"], capture_output=True, text=True, timeout=30,
                           cwd=tempfile.gettempdir())
        status = json.loads(r.stdout)
    except (OSError, ValueError, subprocess.TimeoutExpired) as e:
        answer["message"] = f"Claude Code не ответил: {e}"
        return answer
    answer["ready"] = isinstance(status, dict) and bool(status.get("loggedIn"))
    if not answer["ready"]:
        answer["need_login"] = True
        answer["message"] = "нужно один раз войти в Claude Code"
    return answer


def spoken_words(text):
    """Слова самих реплик - без шапки, времени, подписей и отметок."""
    words = []
    for line in text.splitlines():
        m = re.match(r"\[[\d:]+\](?: [^:]{1,40}:)?(.*)", line)
        if m:
            words += m.group(1).split()
    return words


def make(task_path, text_path, out_path):
    with open(task_path, encoding="utf-8") as f:
        task = f.read().strip()
    with open(text_path, encoding="utf-8") as f:
        text = f.read()
    if len(spoken_words(text)) < MIN_WORDS:
        sys.exit("ОШИБКА: в записи почти нет речи, итоги подводить не по чему")
    state = check()
    if not state["ready"]:
        sys.exit(f"ОШИБКА: {state['message']}")
    # Только модель: без инструментов, без подключённых сервисов (почта, диск, календарь) и без истории.
    # Рабочая папка пустая, чтобы в итоги не попали заметки из чужих проектов.
    with tempfile.TemporaryDirectory() as empty:
        try:
            r = subprocess.run([state["claude"], "-p", task, "--output-format", "text", "--tools", "",
                                "--strict-mcp-config", "--no-session-persistence"],
                               input=text, capture_output=True, text=True, timeout=TIMEOUT_SEC, cwd=empty,
                               env=dict(os.environ, ENABLE_CLAUDEAI_MCP_SERVERS="false"))
        except subprocess.TimeoutExpired:
            sys.exit(f"ОШИБКА: Claude Code не ответил за {TIMEOUT_SEC // 60} мин")
    answer = (r.stdout or "").strip()
    if r.returncode != 0 or not answer:
        lines = ((r.stderr or "").strip() or answer).splitlines()  # про лимиты и вход он пишет то туда, то сюда
        sys.exit(f"ОШИБКА: {lines[-1] if lines else f'Claude Code закончил с кодом {r.returncode}'}")
    with open(out_path, "w", encoding="utf-8") as f:
        f.write(answer + "\n")
    print(f"готово: {out_path}")


if __name__ == "__main__":
    # «Стоп» в программе присылает SIGTERM: превращаем его в обычный выход, чтобы закрылся и Claude Code.
    signal.signal(signal.SIGTERM, lambda *_: sys.exit("ОШИБКА: остановлено"))
    if sys.argv[1:] == ["--check"]:
        print(json.dumps(check(), ensure_ascii=False))
    elif len(sys.argv) == 4:
        make(*sys.argv[1:])
    else:
        print(__doc__)
