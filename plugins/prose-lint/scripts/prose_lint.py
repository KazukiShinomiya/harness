#!/usr/bin/env python3
"""PostToolUse: 書いた Markdown に yomiyasu の lint をかけ、見直し候補を返す。

止めはしない。候補は additionalContext で Claude に、件数は systemMessage で
利用者に見せる。直すかどうかは文脈を読んで決めるもので、ここでは判定しない。

lint の本体は yomiyasu プラグイン（nanaism/yomiyasu）のものを使う。写しを
このリポジトリに持たないのは、上流の更新を追う手間をこちらへ移さないため。
場所は installed_plugins.json の installPath から引くので、版が上がって
置き場所が変わっても追える。

止めないが、黙りもしない（README「『黙らない』は session-harness にも適用する」）。
lint が無い・落ちた・時間切れなどのときは、理由を systemMessage で利用者に見せて
終了コード 0 で終わる。推敲の補助であって安全装置ではないので、作業は止めない。
黙るのは、対象外のファイルと候補 0 件のときだけ（どちらも正常な結果）。
"""

import fnmatch
import json
import os
import subprocess
import sys
from pathlib import Path

EXTS = (".md", ".markdown")
# 指示書の類。箇条書き中心で命令形が並ぶのが正しい形なので、lint の対象にしない。
EXCLUDE_NAMES = ("CLAUDE.md", "CLAUDE.local.md", "AGENTS.md", "SKILL.md", "MEMORY.md")
# 文書の形によって当たり前に出る規則。人に見せる文書でも箇条書きが多いのは普通だ。
IGNORE_RULES = ("excess_list",)
# 文書全体で 1 件だけ出る規則。Edit / MultiEdit のときは返さない（changed_lines 参照）。
DOC_RULES = ("excess_bold", "excess_list", "bold_label_list", "negative_parallelism_density")
MAX_BYTES = 1024 * 1024
TIMEOUT = 8
SNIPPET = 80


def option_list(key):
    """userConfig の multiple 値（カンマ区切りで届く。guardrails/_common.py 参照）。"""
    raw = os.environ.get("CLAUDE_PLUGIN_OPTION_" + key.upper(), "")
    return [item.strip() for item in raw.split(",") if item.strip()]


def option_int(key, default):
    raw = os.environ.get("CLAUDE_PLUGIN_OPTION_" + key.upper(), "").strip()
    try:
        value = int(raw)
    except ValueError:
        return default
    return value if value > 0 else default


def find_lint():
    """yomiyasu_lint.py の場所。PROSE_LINT_YOMIYASU があればそれを優先する。"""
    override = os.environ.get("PROSE_LINT_YOMIYASU", "").strip()
    if override:
        path = Path(override)
        return path if path.is_file() else None
    config = os.environ.get("CLAUDE_CONFIG_DIR", "").strip()
    base = Path(config) if config else Path.home() / ".claude"
    try:
        data = json.loads((base / "plugins" / "installed_plugins.json").read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None
    entries = data.get("plugins", {}).get("yomiyasu@yomiyasu", [])
    if not isinstance(entries, list):
        return None
    # user と project の両方に入っていることがある。新しく入れた方を先に試す。
    entries = sorted(
        (e for e in entries if isinstance(e, dict)),
        key=lambda e: str(e.get("lastUpdated", "")),
        reverse=True,
    )
    for entry in entries:
        path = Path(str(entry.get("installPath", ""))) / "scripts" / "yomiyasu_lint.py"
        if path.is_file():
            return path
    return None


def excluded(path):
    if path.suffix.lower() not in EXTS:
        return True
    if path.name in EXCLUDE_NAMES:
        return True
    if ".claude" in path.parts:
        return True
    for pattern in option_list("exclude"):
        if fnmatch.fnmatch(path.name, pattern) or fnmatch.fnmatch(str(path), pattern):
            return True
    return False


def warn(reason):
    """異常を利用者に見せる。Claude にも同じ文を渡す（lint されていないと分かるように）。"""
    message = "prose-lint: lint できなかった -- " + reason
    json.dump(
        {
            "systemMessage": message,
            "hookSpecificOutput": {"hookEventName": "PostToolUse", "additionalContext": message},
        },
        sys.stdout,
    )


def changed_lines(event, content):
    """Edit / MultiEdit で書き換えた行（1 始まり）。ファイル全体を見るときは None。

    書き換えた位置は new_string が今のファイルのどこにあるかで決める。tool_input だけで
    決まり、tool_response の形に寄りかからない。同じ文字列が何か所にもあれば全部を
    書き換えた行とみなす（多めに拾う方へ倒す）。1 か所も見つからなければ（直後に別の
    書き込みがあったなど）、決められないので全体へ戻す。
    """
    tool = event.get("tool_name")
    tool_input = event.get("tool_input") or {}
    if tool == "Edit":
        edits = [tool_input]
    elif tool == "MultiEdit":
        edits = tool_input.get("edits")
        if not isinstance(edits, list):
            return None
    else:
        return None
    lines = set()
    for edit in edits:
        new = edit.get("new_string") if isinstance(edit, dict) else None
        if not isinstance(new, str):
            return None
        if not new.strip():
            continue  # 消しただけの編集には、検査する行が無い
        start = content.find(new)
        if start < 0:
            return None
        while start >= 0:
            first = content.count("\n", 0, start) + 1
            lines.update(range(first, first + new.rstrip("\n").count("\n") + 1))
            start = content.find(new, start + 1)
    return lines


def one_line(text):
    text = " ".join(str(text).split())
    return text if len(text) <= SNIPPET else text[: SNIPPET - 1] + "…"


def main():
    try:
        event = json.load(sys.stdin)
    except ValueError:
        return warn("フックの入力が JSON として読めない")
    if not isinstance(event, dict):
        return warn("フックの入力が JSON オブジェクトでない")
    raw = (event.get("tool_input") or {}).get("file_path")
    if not isinstance(raw, str) or not raw:
        return
    path = Path(raw)
    if not path.is_absolute():
        path = Path(event.get("cwd") or os.getcwd()) / path
    if excluded(path) or not path.is_file():
        return
    try:
        if path.stat().st_size > MAX_BYTES:
            return warn("%s が %d バイトを超える" % (path.name, MAX_BYTES))
        text = path.read_bytes()
    except OSError as e:
        return warn("%s を読めない (%s)" % (path.name, e.__class__.__name__))

    lint = find_lint()
    if lint is None:
        return warn(
            "yomiyasu の lint が見つからない。/plugin install yomiyasu@yomiyasu で入れるか、"
            "要らなければ prose-lint を外すこと"
        )
    # ファイル名ではなく標準入力で渡す。lint は作業フォルダの外と、点で始まる
    # 部分を含むパスを読まない決まりなので、名前で渡すと断られることがある。
    # cwd をファイルの場所にするのは、プロジェクトの .yomiyasu-words/ を拾わせるため。
    try:
        proc = subprocess.run(
            [sys.executable, "-I", str(lint), "--json", "-"],
            input=text,
            capture_output=True,
            cwd=str(path.parent),
            timeout=TIMEOUT,
        )
    except subprocess.TimeoutExpired:
        return warn("lint が %d 秒で終わらなかった (%s)" % (TIMEOUT, path.name))
    except (OSError, subprocess.SubprocessError) as e:
        return warn("lint を起動できない (%s)" % e.__class__.__name__)
    if proc.returncode != 0:
        tail = proc.stderr.decode("utf-8", "replace").strip().splitlines()
        err = one_line(tail[-1]) if tail else ""
        return warn("lint が終了コード %d で終わった (%s) %s" % (proc.returncode, lint, err))
    try:
        report = json.loads(proc.stdout)
    except ValueError:
        return warn("lint の出力が JSON として読めない (%s)" % lint)

    ignore = set(IGNORE_RULES) | set(option_list("ignore_rules"))
    findings = [
        f for f in report.get("findings", [])
        if isinstance(f, dict) and f.get("rule") not in ignore
    ]
    total = len(findings)
    scope = changed_lines(event, text.decode("utf-8", "replace"))
    if scope is not None:
        # 文書全体で 1 件だけ出る規則（太字の多さなど）は、書き換えた行の責任と言えないので外す
        findings = [
            f for f in findings
            if f.get("rule") not in DOC_RULES and f.get("line") in scope
        ]
    if not findings:
        return

    limit = option_int("max_findings", 8)
    shown = findings[:limit]
    version = report.get("tool_version", "?")
    if scope is None:
        where_text = "%s に見直し候補 %d 件" % (path, total)
        short = "%s に見直し候補 %d 件" % (path.name, total)
    else:
        where_text = "%s の書き換えた行に見直し候補 %d 件（ファイル全体では %d 件）" % (
            path, len(findings), total)
        short = "%s の書き換えた行に見直し候補 %d 件" % (path.name, len(findings))
    lines = [
        "prose-lint (yomiyasu %s): %s。"
        "誤りの判定ではない。文脈と照らして、直すかどうかを決めること。"
        % (version, where_text)
    ]
    for f in shown:
        line = f.get("line")
        where = "L%s" % line if line else "-"
        lines.append(
            "- %s [%s] %s: %s"
            % (where, f.get("severity", "?"), f.get("rule", "?"), one_line(f.get("snippet", "")))
        )
    if len(findings) > len(shown):
        lines.append(
            "- ほか %d 件。全件: python3 -I %s - < %s"
            % (len(findings) - len(shown), lint, path)
        )

    json.dump(
        {
            "systemMessage": "prose-lint: " + short,
            "hookSpecificOutput": {
                "hookEventName": "PostToolUse",
                "additionalContext": "\n".join(lines),
            },
        },
        sys.stdout,
    )


if __name__ == "__main__":
    try:
        main()
    except Exception as e:  # 止めないが黙らない
        try:
            warn("内部の誤り (%s: %s)" % (e.__class__.__name__, one_line(e)))
        except Exception:
            pass
    sys.exit(0)
