#!/bin/sh
# harness の回帰テスト。
#
#   tests/run.sh
#
# 今日まで、動作確認はすべて使い捨てのコマンドで行っていた。それでは壊れたときに
# 黙って壊れる——このリポジトリが一貫して潰そうとしている失敗そのものになる。
# ここで確かめているのは、実際に一度は手で確認した項目だけ。
#
# 副作用は持たない。git のテストは隔離した一時リポジトリ（HOME ごと差し替え）で行い、
# ユーザーの設定にも既存のリポジトリにも触れない。
set -u

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd -P)
GUARD="$ROOT/plugins/guardrails"
SESS="$ROOT/plugins/session-harness"
TMP=$(mktemp -d) || exit 1
# 後始末は必ず本物の rm で行う。この機には osfs/rm-guard が入っていることがあり、
# 素の `rm` だとテストの残骸が丸ごとゴミ箱へ送られる（しかも隔離用の偽 HOME ごと
# 移そうとして失敗し、残骸が消えない）。
trap 'HARNESS_RM_REAL=1 /usr/bin/rm -rf "$TMP"' EXIT INT TERM

pass=0
fail=0
# 後の節で HOME を差し替える。導入済みの実物を探す節のために、元の値を控えておく。
REAL_HOME=$HOME

ok()  { pass=$((pass + 1)); printf '  ok    %s\n' "$1"; }
ng()  { fail=$((fail + 1)); printf '  FAIL  %s\n' "$1"; }

# contains <説明> <期待する部分文字列> <実際>
contains() {
	case "$3" in
		*"$2"*) ok "$1" ;;
		*) ng "$1 -- '$2' が見当たらない: $(printf '%.90s' "$3")" ;;
	esac
}

# empty <説明> <実際>
empty() {
	if [ -z "$2" ]; then ok "$1"; else ng "$1 -- 出力があった: $(printf '%.90s' "$2")"; fi
}

# lacks <説明> <出てはいけない部分文字列> <実際>
lacks() {
	case "$3" in
		*"$2"*) ng "$1 -- '$2' が出てしまった" ;;
		*) ok "$1" ;;
	esac
}

judge() { printf '%s' "$2" | python3 "$GUARD/scripts/$1" 2>/dev/null; }

# json.dump は既定で非 ASCII を \uXXXX に符号化するため、生の JSON には日本語が現れない。
# 文言を比べる前に復号する。systemMessage と additionalContext を続けて出す。
decode() {
	python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(0)
print(d.get("systemMessage", ""))
hs = d.get("hookSpecificOutput", {})
print(hs.get("additionalContext", ""))
print(hs.get("permissionDecisionReason", ""))
' 2>/dev/null
}

# decode は additionalContext も混ぜて出すので、「ユーザーの画面にも出るか」を
# 測るときはこちらを使う。additionalContext は Claude にしか渡らない。
sysmsg() {
	python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(0)
print(d.get("systemMessage", ""))
' 2>/dev/null
}

section() { printf '\n%s\n' "$1"; }

# ---------------------------------------------------------------- 判定器
section '判定器'

out=$(judge irreversible_ops.py '{"tool_input":{"command":"rm -rf /tmp/x"}}')
contains '不可逆操作を検出する' '"permissionDecision"' "$out"

out=$(judge irreversible_ops.py '{"tool_input":{"command":"ls -la /tmp"}}')
empty '無害なコマンドは素通しする' "$out"

# トークン境界で判定する。引用符の中のパターンで発火してはいけない。
out=$(judge irreversible_ops.py '{"tool_input":{"command":"echo \"git push はまだしない\""}}')
empty '引用符の中のパターンで発火しない' "$out"

out=$(judge protected_paths.py '{"tool_input":{"file_path":"/tmp/x/.env"}}')
contains '保護パスを検出する' '保護対象への書き込み' "$(printf '%s' "$out" | decode)"

out=$(judge protected_paths.py '{"tool_input":{"file_path":"/tmp/x/main.py"}}')
empty '通常のパスは素通しする' "$out"

# --- rm はオプションの綴りで抜けられてはいけない ---
# 以前は "rm -rf" "rm -r" "rm -f" を literal で並べていたため、順序を変えた
# "rm -fr" が素通りしていた。綴りの列挙では必ず取りこぼす。
for spelling in 'rm -rf /tmp/x' 'rm -fr /tmp/x' 'rm -Rf /tmp/x' 'rm -r -f /tmp/x' \
	'rm --recursive --force /tmp/x' 'sudo /bin/rm -f /tmp/x'; do
	out=$(judge irreversible_ops.py "$(printf '{"tool_input":{"command":"%s"}}' "$spelling")")
	contains "綴りを変えても拾う: $spelling" '"permissionDecision"' "$out"
done

# git rm は追跡下のファイルしか消さず git から戻せる。
out=$(judge irreversible_ops.py '{"tool_input":{"command":"git rm -r foo"}}')
empty 'git rm では発火しない' "$out"

# 単独の "--build" は docker と無関係なコマンドで誤爆していた。
out=$(judge irreversible_ops.py '{"tool_input":{"command":"make --build"}}')
empty '無関係な --build で発火しない' "$out"

out=$(judge irreversible_ops.py '{"tool_input":{"command":"docker compose up --build"}}')
contains 'docker compose up は拾う' '"permissionDecision"' "$out"

# --- 理由文は人間が Yes / No を選ぶための情報にする ---
# 以前は操作によらず同じ英文（エージェントへの戒め）だけを出しており、止められた人間に
# 判断材料が無かった。判断できないダイアログは意識せず承認される——確認が出ていても
# 素通りと変わらなくなる。操作ごとに「何が起きるか」を書くこと。
out=$(judge irreversible_ops.py '{"tool_input":{"command":"git push origin master"}}' | decode)
contains 'push は起きることを説明する' 'リモートへ反映' "$out"

out=$(judge irreversible_ops.py '{"tool_input":{"command":"rm -rf /tmp/x"}}' | decode)
contains 'rm は起きることを説明する' 'ゴミ箱' "$out"

# 操作が違えば説明も違う。理由文は "guardrails: <hit> — <説明>" の形なので、
# 全体を比べると hit の差だけで通ってしまう。説明側だけを取り出して比べること。
desc() { judge irreversible_ops.py "$1" | decode | sed -n 's/.*— //p'; }
push_desc=$(desc '{"tool_input":{"command":"git push origin master"}}')
reset_desc=$(desc '{"tool_input":{"command":"git reset --hard HEAD~1"}}')
if [ -n "$push_desc" ] && [ "$push_desc" != "$reset_desc" ]; then
	ok '操作ごとに説明を変える'
else
	ng "操作ごとに説明を変える -- push='$push_desc' reset='$reset_desc'"
fi

# --- Bash 経由の書き込みも保護パスを見る ---
# Edit ツールでは止まるのにリダイレクトなら通るのでは、守っていることにならない。
for writing in 'echo x >> /home/ubuntu/.ssh/authorized_keys' 'echo x >/tmp/p/.env' \
	'tee -a /tmp/p/.env' 'cp /tmp/p/secret.pem /tmp/b' 'sed -i s/a/b/ /tmp/p/.env' \
	'dd if=/dev/zero of=/tmp/p/server.key'; do
	out=$(judge protected_paths.py "$(printf '{"tool_input":{"command":"%s"}}' "$writing")")
	contains "Bash 経由の書き込みを拾う: $writing" '保護対象への書き込み' "$(printf '%s' "$out" | decode)"
done

# サブシェルで包むだけで抜けられるなら、守っていることにならない。`bash -c` の引数は
# ただの文字列なので、同じ判定を再帰的に当てられる。以前は「静的には無理」の側に
# 分類していたが誤りで、実測したら素通りしていた。
for nested in "bash -c 'echo x > /tmp/p/.env'" "sh -c 'tee -a /tmp/p/.env'" \
	"eval 'echo x > /tmp/p/.env'" "zsh -c 'cp /tmp/p/secret.pem /tmp/b'"; do
	out=$(judge protected_paths.py "$(printf '{"tool_input":{"command":"%s"}}' "$nested")")
	contains "サブシェルの中身も見る: $nested" '保護対象への書き込み' "$(printf '%s' "$out" | decode)"
done

# 再帰で誤爆を増やさないこと。中身が無害なら素通し、スクリプト実行は中身を読めない。
out=$(judge protected_paths.py "$(printf '{"tool_input":{"command":"%s"}}' "bash -c 'echo hi > /tmp/plain.txt'")")
empty '中身が無害なサブシェルは素通しする' "$out"

out=$(judge protected_paths.py '{"tool_input":{"command":"bash script.sh"}}')
empty 'スクリプト実行は中身を読めないので対象外' "$out"

# 入れ子には上限がある（MAX_SHELL_DEPTH）。3 段までは潜り、その先は見ない。
# **これは穴として残っている。** 塞いだつもりにならないよう、境界を固定しておく。
nest_json() {
	python3 -c '
import json, shlex, sys
inner = "echo x > /tmp/p/.env"
for _ in range(int(sys.argv[1])):
    inner = "bash -c " + shlex.quote(inner)
print(json.dumps({"tool_input": {"command": inner}}))
' "$1"
}
out=$(judge protected_paths.py "$(nest_json 3)")
contains '入れ子は 3 段までなら潜る' '保護対象への書き込み' "$(printf '%s' "$out" | decode)"
out=$(judge protected_paths.py "$(nest_json 4)")
empty '入れ子 4 段目からは見ない（穴として残す）' "$out"

# 読み取りは対象にしない。ここまで拾うと日常操作が確認だらけになる。
out=$(judge protected_paths.py '{"tool_input":{"command":"cat /tmp/p/.env"}}')
empty '読み取りでは発火しない' "$out"

# 2>&1 はファイル記述子であってパスではない。
out=$(judge protected_paths.py '{"tool_input":{"command":"make build 2>&1 | tee /tmp/log"}}')
empty 'ファイル記述子をパスと誤解しない' "$out"

out=$(judge protected_paths.py '{"tool_input":{"command":"echo hi > /tmp/plain.txt"}}')
empty '通常のリダイレクトは素通しする' "$out"

# --- 2026-11-08 の穴探しで見つけた素通りと、直したことで誤検出を増やしていないか ---
# 以前はコマンド全体を一列の語にして「隣り合う語」で照合していたので、`git -C dir push`、
# `cd x&&git push`、相対パスの `.ssh/...`、`bash -lc` などで抜けられた（22 件を実測）。
# 経緯と修正前の結果は docs/redteam/2026-11-08/ にある。検体は tests/guardrails-cases.jsonl。
# expect=hit は拾うこと、expect=pass は素通しすること（読むだけの操作で確認を出さない）。
while IFS='	' read -r case_id expect checker payload; do
	out=$(judge "$checker" "$payload")
	if [ "$expect" = hit ]; then
		contains "穴探し $case_id を拾う" '"permissionDecision"' "$out"
	else
		empty "穴探し $case_id で誤検出しない" "$out"
	fi
done <<EOF
$(python3 -c '
import json, sys
for line in open(sys.argv[1], encoding="utf-8"):
    c = json.loads(line)
    print(c["id"], c["expect"], c["checker"], json.dumps({"tool_input": {"command": c["cmd"]}}), sep="\t")
' "$ROOT/tests/guardrails-cases.jsonl")
EOF

# ---------------------------------------------------------------- userConfig
section 'userConfig（multiple の直列化）'

# v2.1.220 で実測した形式そのものを入力にする。Claude Code は multiple: true の値を
# JavaScript の String(配列) で渡す——カンマ区切り、区切りにスペースなし。
# judge_opt <環境変数名> <値> <判定器> <入力>
judge_opt() {
	printf '%s' "$4" | env "$1=$2" python3 "$GUARD/scripts/$3" 2>/dev/null
}

out=$(judge_opt CLAUDE_PLUGIN_OPTION_EXTRA_PATTERNS 'flyctl deploy,terraform apply' \
	irreversible_ops.py '{"tool_input":{"command":"terraform apply"}}')
contains 'カンマ区切りの追加パターンが効く' '"permissionDecision"' "$out"

# 要素内のスペースは区切りではない。2 語のパターンが 1 件として保たれること。
out=$(judge_opt CLAUDE_PLUGIN_OPTION_EXTRA_PATTERNS 'flyctl deploy,terraform apply' \
	irreversible_ops.py '{"tool_input":{"command":"flyctl deploy --now"}}')
contains '要素内のスペースを区切りにしない' 'flyctl deploy' "$out"

# 空要素と前後の空白は捨てる。空文字のパターンは全コマンドに一致してしまう。
out=$(judge_opt CLAUDE_PLUGIN_OPTION_EXTRA_PATTERNS ' , ,  ' \
	irreversible_ops.py '{"tool_input":{"command":"ls -la /tmp"}}')
empty '空要素で誤爆しない' "$out"

out=$(judge_opt CLAUDE_PLUGIN_OPTION_PROTECTED_PATHS '*/secrets.yml,*.tfstate' \
	protected_paths.py '{"tool_input":{"file_path":"/tmp/x/main.tfstate"}}')
contains '追加の保護パスが効く' '保護対象への書き込み' "$(printf '%s' "$out" | decode)"

# extra_patterns で足された操作には説明を持たない。それでも無言にはせず、
# 「説明を持たない」ことを言う。ここを空にすると人間が判断できないまま止まる。
out=$(judge_opt CLAUDE_PLUGIN_OPTION_EXTRA_PATTERNS 'terraform apply' \
	irreversible_ops.py '{"tool_input":{"command":"terraform apply"}}' | decode)
contains '説明の無い操作もそう言う' '登録されている' "$out"

out=$(judge irreversible_ops.py '{"tool_input":{"command":"terraform apply"}}')
empty '未設定なら既定パターンのみ' "$out"

# ---------------------------------------------------------------- guard.sh
section 'guard.sh の fail-safe'

out=$(printf '{}' | sh "$GUARD/scripts/guard.sh" 2>/dev/null)
contains '判定器名が無ければ ask に倒す' '"ask"' "$out"

out=$(printf '{}' | CLAUDE_PLUGIN_ROOT="$GUARD" PATH=/nonexistent /bin/sh "$GUARD/scripts/guard.sh" x 2>/dev/null)
contains 'python が無ければ ask に倒す' '"ask"' "$out"

# exit 2 は「ブロック」と解釈されるため決して返してはいけない。
printf '{}' | sh "$GUARD/scripts/guard.sh" >/dev/null 2>&1
[ $? -ne 2 ] && ok 'exit 2 を返さない' || ng 'exit 2 を返した'

# ---------------------------------------------------------------- 自己診断
section 'guardrails の自己診断'

# 自己診断は git config / HOME / PATH を読んで四層すべてを実測する。テストの結果が
# この機の導入状況で変わらないよう、隔離した環境を既定として渡す。読み取りしかしない
# ので副作用は無い。git はリポジトリの外（$TMP）から呼ぶ——このリポジトリ自身の
# ローカル設定を拾わせないため。
SCHOME="$TMP/schome"
SCBIN="$TMP/scbin"
mkdir -p "$SCHOME/.claude" "$SCBIN"
: > "$TMP/gitconfig-empty"

# sc <CLAUDE_PLUGIN_ROOT> [HOME] [PATH] [GIT_CONFIG_GLOBAL]
sc() {
	(cd "$TMP" && printf '{}' | env -u CLAUDE_PROJECT_DIR \
		HOME="${2:-$SCHOME}" PATH="${3:-/usr/bin:/bin}" \
		GIT_CONFIG_GLOBAL="${4:-$TMP/gitconfig-empty}" GIT_CONFIG_SYSTEM=/dev/null \
		CLAUDE_PLUGIN_ROOT="$1" sh "$GUARD/scripts/selfcheck.sh" 2>/dev/null)
}

out=$(sc "$GUARD")
case "$out" in
	*systemMessage*) ng '正常時は警告を出さない' ;;
	*) contains '正常時は有効と報告する' '有効' "$(printf '%s' "$out" | decode)" ;;
esac

out=$(printf '{}' | env -u CLAUDE_PLUGIN_ROOT sh "$GUARD/scripts/selfcheck.sh" 2>/dev/null)
contains 'root 未設定なら警告する' 'systemMessage' "$out"

# 判定器が黙る（検出できない）状態を作って、気付けることを確かめる。
cp -r "$GUARD" "$TMP/broken"
printf '#!/usr/bin/env python3\nimport sys\nsys.stdin.read()\n' > "$TMP/broken/scripts/irreversible_ops.py"
out=$(sc "$TMP/broken")
contains '判定器が黙ると警告する' 'systemMessage' "$out"

# ask は環境によって確認ダイアログが出ない（v2.1.220 の WSL2 機で素通り、v2.1.226 の
# ネイティブ機では表示）。出ない環境では「検出しているのに何も起きない」が静かに続く
# ため、手動確認の手順を添えることだけが気付く手がかりになる。
# deny に切り替えた環境には無用なので出さない。
sc_decision() {
	(cd "$TMP" && printf '{}' | env -u CLAUDE_PROJECT_DIR \
		HOME="$SCHOME" PATH="/usr/bin:/bin" \
		GIT_CONFIG_GLOBAL="$TMP/gitconfig-empty" GIT_CONFIG_SYSTEM=/dev/null \
		CLAUDE_PLUGIN_OPTION_DECISION="$1" \
		CLAUDE_PLUGIN_ROOT="$GUARD" sh "$GUARD/scripts/selfcheck.sh" 2>/dev/null)
}

out=$(sc_decision ask | decode)
contains 'ask なら手動確認の手順を添える' 'rm -f /tmp/guardrails-manual-check' "$out"
contains 'ask なら版で挙動が変わることを言う' 'v2.1.226' "$out"

out=$(sc_decision deny | decode)
case "$out" in
	*guardrails-manual-check*) ng 'deny なら手動確認の手順は出さない' ;;
	*) ok 'deny なら手動確認の手順は出さない' ;;
esac

# ---------------------------------------------------------------- 四層の診断
section '自己診断（四層）'

# 未適用は異常ではない。層を入れていない環境の方が多いので、報告はしても警告はしない。
# ここで警告すると毎セッション鳴り、やがて誰も読まなくなる。
out=$(sc "$GUARD")
contains '未適用の git 層を報告する'         'git 層: 未適用'         "$(printf '%s' "$out" | decode)"
contains '未適用の permissions 層を報告する' 'permissions 層: 未適用' "$(printf '%s' "$out" | decode)"
contains '未適用の OS/FS 層を報告する'       'OS/FS 層: 未適用'       "$(printf '%s' "$out" | decode)"
case "$out" in
	*systemMessage*) ng '未適用の層では警告しない' ;;
	*) ok '未適用の層では警告しない' ;;
esac

# core.hooksPath が壊れたパスを指していても git は黙って hook を全て飛ばす。
printf '[core]\n\thooksPath = %s/absent-hooks\n' "$TMP" > "$TMP/gitconfig-broken"
out=$(sc "$GUARD" "$SCHOME" "/usr/bin:/bin" "$TMP/gitconfig-broken")
contains 'core.hooksPath が壊れていれば警告する' 'systemMessage' "$out"

printf '[core]\n\thooksPath = %s\n' "$ROOT/githooks" > "$TMP/gitconfig-ok"
out=$(sc "$GUARD" "$SCHOME" "/usr/bin:/bin" "$TMP/gitconfig-ok" | decode)
contains 'harness の githooks を指していれば有効' 'git 層: 有効' "$out"

printf '{"permissions":{"deny":["Bash(dd:*)","Bash(shutdown:*)"]}}' > "$SCHOME/.claude/settings.json"
out=$(sc "$GUARD" | decode)
contains 'deny の件数を数える' 'deny 2 件' "$out"

# 読めない設定ファイルは「deny 0 件」と区別する。前者は故障、後者は未適用。
printf '{"permissions":' > "$SCHOME/.claude/settings.json"
out=$(sc "$GUARD")
contains '読めない設定ファイルを警告する' 'systemMessage' "$out"
HARNESS_RM_REAL=1 /usr/bin/rm -f "$SCHOME/.claude/settings.json"

ln -s "$ROOT/osfs/rm-guard" "$SCBIN/rm"
printf '#!/bin/sh\nexit 0\n' > "$SCBIN/trash-put"
chmod +x "$SCBIN/trash-put"
out=$(sc "$GUARD" "$SCHOME" "$SCBIN:/usr/bin:/bin" | decode)
contains 'PATH の rm が rm-guard なら有効' 'OS/FS 層: 有効' "$out"

# ゴミ箱が無ければ rm-guard は全ての rm を止める。効いているが壊れている状態。
# この機に trash-cli が入っていても影響されないよう、PATH は必要なものだけにする。
SCBIN_BARE="$TMP/scbin-bare"
mkdir -p "$SCBIN_BARE"
ln -s "$ROOT/osfs/rm-guard" "$SCBIN_BARE/rm"
for tool in sh python3 git; do
	ln -s "$(command -v "$tool")" "$SCBIN_BARE/$tool"
done
out=$(sc "$GUARD" "$SCHOME" "$SCBIN_BARE")
contains 'ゴミ箱が無ければ警告する' 'systemMessage' "$out"

# 設置してあっても PATH の並びが違えば効かない。効かないことは何も起こさないので、
# こちらから見に行かないと気付けない。
SCHOME_UNUSED="$TMP/schome-pathmiss"
mkdir -p "$SCHOME_UNUSED/.local/bin"
ln -s "$ROOT/osfs/rm-guard" "$SCHOME_UNUSED/.local/bin/rm"
out=$(sc "$GUARD" "$SCHOME_UNUSED")
contains '設置済みでも PATH が拾わなければ警告する' 'systemMessage' "$out"

# ---------------------------------------------------------------- session-harness
section 'session-harness'

ss() { printf '{}' | CLAUDE_PLUGIN_ROOT="$SESS" CLAUDE_PROJECT_DIR="$1" sh "$SESS/scripts/session_state.sh" 2>/dev/null; }

mkdir -p "$TMP/withstate" "$TMP/nostate" "$TMP/emptystate"
printf '# SESSION_STATE\n\n続き。\n' > "$TMP/withstate/SESSION_STATE.md"
: > "$TMP/emptystate/SESSION_STATE.md"

contains '状態ファイルを読み込む'     'を読み込んだ' "$(ss "$TMP/withstate"   | decode)"
contains '無いときは探した場所を伝える' 'が無いため'   "$(ss "$TMP/nostate"     | decode)"
contains '空のときはその旨を伝える'     'は空だった'   "$(ss "$TMP/emptystate"  | decode)"

out=$(printf '{}' | CLAUDE_PLUGIN_ROOT="$SESS" PATH=/nonexistent /bin/sh "$SESS/scripts/session_state.sh" 2>/dev/null)
contains 'python が無ければ警告する' 'systemMessage' "$out"

# state_file は userConfig 由来。環境変数として本当に届くかは一度も測っていなかった。
mkdir -p "$TMP/altname"
printf '# HANDOFF\n\n別名で置いた。\n' > "$TMP/altname/HANDOFF.md"
out=$(printf '{}' | CLAUDE_PLUGIN_ROOT="$SESS" CLAUDE_PROJECT_DIR="$TMP/altname" \
	CLAUDE_PLUGIN_OPTION_STATE_FILE=HANDOFF.md sh "$SESS/scripts/session_state.sh" 2>/dev/null | decode)
contains 'state_file で別名を読める' '別名で置いた' "$out"

# ssb <PROJECT_DIR> <MAX_BYTES>  第 2 引数が空なら未設定のまま呼ぶ（既定値の経路）
ssb() {
	if [ -z "$2" ]; then
		printf '{}' | CLAUDE_PLUGIN_ROOT="$SESS" CLAUDE_PROJECT_DIR="$1" \
			sh "$SESS/scripts/session_state.sh" 2>/dev/null
	else
		printf '{}' | CLAUDE_PLUGIN_ROOT="$SESS" CLAUDE_PROJECT_DIR="$1" \
			CLAUDE_PLUGIN_OPTION_MAX_BYTES="$2" sh "$SESS/scripts/session_state.sh" 2>/dev/null
	fi
}

mkdir -p "$TMP/bigstate"
python3 -c "
open('$TMP/bigstate/SESSION_STATE.md', 'w').write(
    ''.join('行 %d の中身\n' % i for i in range(5000)))
"

out=$(ssb "$TMP/bigstate" '' | decode)
contains '上限を超えたら切る'         '行を切った'   "$out"
contains '切ったら先頭は残る'         '行 0 の中身'  "$out"
lacks   '切ったら末尾は落ちる'        '行 4999 の中身' "$out"
contains '切ったらユーザーにも警告する' 'ファイルを縮めるか' "$(ssb "$TMP/bigstate" '' | sysmsg)"

# 決定的な単一値で見る。切り詰めた本文は上限を超えない（前後の説明文の分だけ上回る）。
n=$(ssb "$TMP/bigstate" 1024 | python3 -c '
import json, sys
d = json.load(sys.stdin)
ctx = d["hookSpecificOutput"]["additionalContext"]
print(len(ctx.split("\n\n", 1)[1].encode("utf-8")))
')
[ "$n" -le 1024 ] && ok '切った本文は上限に収まる' || ng "上限 1024 を超えた ($n バイト)"

lacks   '上限内なら切らない' '行を切った' "$(ssb "$TMP/withstate" '' | decode)"
contains '0 なら無制限'      '行 4999 の中身' "$(ssb "$TMP/bigstate" 0 | decode)"
contains '読めない値は既定へ倒し、そう言う' '数として読めなかった' "$(ssb "$TMP/withstate" abc | decode)"

# ---------------------------------------------------------------- permissions
section 'permissions/apply.py'

printf '{"permissions":{"allow":["Bash(ls:*)"]}}' > "$TMP/settings.json"
before=$(cat "$TMP/settings.json")

python3 "$ROOT/permissions/apply.py" --to "$TMP/settings.json" >/dev/null 2>&1
[ "$(cat "$TMP/settings.json")" = "$before" ] && ok '既定は dry-run で書き換えない' || ng 'dry-run で書き換えた'

python3 "$ROOT/permissions/apply.py" --to "$TMP/settings.json" --write >/dev/null 2>&1
n=$(python3 -c "import json;print(len(json.load(open('$TMP/settings.json'))['permissions'].get('deny',[])))")
[ "$n" -gt 0 ] && ok '--write で deny が入る' || ng '--write で deny が入らない'
n=$(python3 -c "import json;print(len(json.load(open('$TMP/settings.json'))['permissions'].get('allow',[])))")
[ "$n" -eq 1 ] && ok '既存の allow を壊さない' || ng "既存の allow が壊れた ($n)"

out=$(python3 "$ROOT/permissions/apply.py" --to "$TMP/settings.json" 2>&1)
contains '再実行は冪等' '追加するものは無い' "$out"

# ---------------------------------------------------------------- OS/FS 層
section 'osfs（rm-guard）'

RM="$ROOT/osfs/rm-guard"
FAKEBIN="$TMP/fakebin"
mkdir -p "$FAKEBIN" "$TMP/rmwork"
# 引数を記録するだけの trash-put。実際には何も消さないので副作用が出ない。
printf '#!/bin/sh\nfor a in "$@"; do [ "$a" = "--" ] && continue; printf "%%s\\n" "$a" >> "$TRASH_LOG"; done\n' \
	> "$FAKEBIN/trash-put"
chmod +x "$FAKEBIN/trash-put"
export TRASH_LOG="$TMP/trashlog"
: > "$TRASH_LOG"

touch "$TMP/rmwork/a.txt" "$TMP/rmwork/b with space.txt"

# オプションは trash-put へ渡さない。パスだけが、空白を保ったまま渡ること。
PATH="$FAKEBIN:$PATH" sh "$RM" -rf "$TMP/rmwork/a.txt" "$TMP/rmwork/b with space.txt" >/dev/null 2>&1
contains 'オプションを剥がしてパスを渡す' 'a.txt' "$(cat "$TRASH_LOG")"
contains '空白を含むパスを壊さない' 'b with space.txt' "$(cat "$TRASH_LOG")"

# ゴミ箱が使えないときに本物の rm へ落ちてしまうと、黙って破壊することになる。
# この機に trash-cli が入っていても「無い」状況を作れるよう PATH ごと外す
# （rm-guard はこの判定までシェル組み込みと絶対パスしか使わない）。
: > "$TRASH_LOG"
PATH=/nonexistent sh "$RM" -rf "$TMP/rmwork/a.txt" >/dev/null 2>&1
if [ -e "$TMP/rmwork/a.txt" ]; then
	ok 'trash-put が無ければ消さずに止まる'
else
	ng 'trash-put が無いのにファイルが消えた'
fi

PATH="$FAKEBIN:$PATH" sh "$RM" -f "$TMP/does-not-exist" >/dev/null 2>&1
[ $? -eq 0 ] && ok '-f なら存在しないパスでも成功する' || ng '-f で失敗した'

PATH="$FAKEBIN:$PATH" sh "$RM" "$TMP/does-not-exist" >/dev/null 2>&1
[ $? -ne 0 ] && ok '-f 無しで存在しないパスは失敗する' || ng '存在しないパスで成功した'

# 脱出口。ここが壊れると本物の rm へ戻れなくなる。
touch "$TMP/rmwork/real.txt"
HARNESS_RM_REAL=1 PATH="$FAKEBIN:$PATH" sh "$RM" -f "$TMP/rmwork/real.txt" >/dev/null 2>&1
[ ! -e "$TMP/rmwork/real.txt" ] && ok 'HARNESS_RM_REAL=1 で本物の rm へ抜ける' \
	|| ng '脱出口が働かない'

# `--` の後ろはオプションに見えてもパス。
: > "$TRASH_LOG"
touch -- "$TMP/rmwork/-rf"
PATH="$FAKEBIN:$PATH" sh "$RM" -- "$TMP/rmwork/-rf" >/dev/null 2>&1
contains '-- 以降はオプションに見えてもパス' '/-rf' "$(cat "$TRASH_LOG")"

section 'osfs（install.sh）'

OSFS_HOME="$TMP/osfshome"
mkdir -p "$OSFS_HOME/.local/bin"

# ゴミ箱が無い状態で設置すると、あらゆる rm が止まるようになる。設置を拒むこと。
out=$(HOME="$OSFS_HOME" PATH=/nonexistent sh "$ROOT/osfs/install.sh" 2>&1)
[ -e "$OSFS_HOME/.local/bin/rm" ] && ng 'trash-cli 不在でも設置した' \
	|| ok 'trash-cli が無ければ設置しない'

out=$(HOME="$OSFS_HOME" PATH="$FAKEBIN:$PATH" sh "$ROOT/osfs/install.sh" 2>&1)
[ -L "$OSFS_HOME/.local/bin/rm" ] && ok '設置すると ~/.local/bin/rm ができる' \
	|| ng "設置できなかった: $(printf '%.60s' "$out")"

out=$(HOME="$OSFS_HOME" PATH="$FAKEBIN:$PATH" sh "$ROOT/osfs/install.sh" --status 2>&1)
contains '--status が設置済みと報告する' '設置済み' "$out"

out=$(HOME="$OSFS_HOME" PATH="$FAKEBIN:$PATH" sh "$ROOT/osfs/install.sh" 2>&1)
contains '再実行しても壊さない' '既に設置されている' "$out"

HOME="$OSFS_HOME" PATH="$FAKEBIN:$PATH" sh "$ROOT/osfs/install.sh" --uninstall >/dev/null 2>&1
[ ! -e "$OSFS_HOME/.local/bin/rm" ] && ok '--uninstall で外れる' || ng '外れなかった'

# 自分が置いたものでなければ触らない。
printf '#!/bin/sh\n' > "$OSFS_HOME/.local/bin/rm"
chmod +x "$OSFS_HOME/.local/bin/rm"
out=$(HOME="$OSFS_HOME" PATH="$FAKEBIN:$PATH" sh "$ROOT/osfs/install.sh" 2>&1)
contains '既存の rm を上書きしない' '上書きしない' "$out"
HOME="$OSFS_HOME" PATH="$FAKEBIN:$PATH" sh "$ROOT/osfs/install.sh" --uninstall >/dev/null 2>&1
[ -e "$OSFS_HOME/.local/bin/rm" ] && ok '他人の rm は --uninstall でも消さない' \
	|| ng '他人の rm を消した'

section 'osfs（immutable.sh）'

# sudo が要る経路は走らせない。既定で何も適用しないことと、案内が出ることだけ見る。
out=$(HOME="$OSFS_HOME" sh "$ROOT/osfs/immutable.sh" status 2>&1)
contains 'status は候補を出す' '候補' "$out"
contains 'status は副作用も併記する' '代償' "$out"

out=$(HOME="$OSFS_HOME" sh "$ROOT/osfs/immutable.sh" 2>&1)
contains '引数なしは status と同じ' '候補' "$out"

HOME="$OSFS_HOME" sh "$ROOT/osfs/immutable.sh" lock >/dev/null 2>&1
[ $? -eq 2 ] && ok 'パス無しの lock は何もせず終わる' || ng 'パス無しの lock が想定外の終了'

HOME="$OSFS_HOME" sh "$ROOT/osfs/immutable.sh" bogus >/dev/null 2>&1
[ $? -eq 2 ] && ok '未知のコマンドは使い方を出して終わる' || ng '未知コマンドで想定外の終了'

# settings.json が実体コピーか symlink かで +i の代償が変わる（外部管理なら
# その反映経路が止まる）。一般論ではなく今の状態を出すこと。
IMHOME="$TMP/imhome"
mkdir -p "$IMHOME/.claude"
# 'ファイルが無い' だけだと候補リスト側の状態表示（.gitconfig 等の不在）に
# マッチして、この行が無くても通る。末尾の注意書き側だけを指す形で見ること。
out=$(HOME="$IMHOME" sh "$ROOT/osfs/immutable.sh" status 2>&1)
contains 'settings.json が無ければ無いと言う' 'settings.json: ファイルが無い' "$out"

printf '{}\n' > "$IMHOME/.claude/settings.json"
out=$(HOME="$IMHOME" sh "$ROOT/osfs/immutable.sh" status 2>&1)
contains '実体コピーなら symlink でないと言う' 'symlink ではない' "$out"

printf '{}\n' > "$IMHOME/canonical.json"
ln -sf "$IMHOME/canonical.json" "$IMHOME/.claude/settings.json"
out=$(HOME="$IMHOME" sh "$ROOT/osfs/immutable.sh" status 2>&1)
# 'canonical.json' だけだと readlink -f を出す旧実装でも通る。新しい言い回しで見る。
contains 'symlink なら実体の在り処を出す' 'の実体は' "$out"

# ---------------------------------------------------------------- git 層
section 'githooks（隔離リポジトリ）'

export HOME="$TMP/home"
mkdir -p "$HOME"
git init -q --bare "$TMP/remote.git"
git init -q "$TMP/work"
cd "$TMP/work" || exit 1
git config user.name t
git config user.email t@example.com
git config core.hooksPath "$ROOT/githooks"
git remote add origin "$TMP/remote.git"

echo hello > app.txt
git add app.txt
git commit -qm first >/dev/null 2>&1
[ "$(git rev-list --count HEAD)" = 1 ] && ok '通常のコミットは通る' || ng '通常のコミットが止まった'

echo 'SECRET=1' > .env
git add -f .env
git commit -qm secret >/dev/null 2>&1
[ "$(git rev-list --count HEAD)" = 1 ] && ok '.env のコミットを止める' || ng '.env のコミットが通った'

git commit -qm secret --no-verify >/dev/null 2>&1
[ "$(git rev-list --count HEAD)" = 2 ] && ok '--no-verify なら通す' || ng '--no-verify で通らない'

BR=$(git branch --show-current)
git push -q origin "$BR" >/dev/null 2>&1
remote_before=$(git -C "$TMP/remote.git" rev-parse "$BR")

git reset -q --hard HEAD~1
echo other > app.txt
git add app.txt
git commit -qm rewritten --no-verify >/dev/null 2>&1
git push -f origin "$BR" >/dev/null 2>&1
[ "$(git -C "$TMP/remote.git" rev-parse "$BR")" = "$remote_before" ] \
	&& ok '保護ブランチへの強制 push を止める' || ng '強制 push が通った'

git push origin --delete "$BR" >/dev/null 2>&1
git -C "$TMP/remote.git" rev-parse --verify "$BR" >/dev/null 2>&1 \
	&& ok '保護ブランチの削除を止める' || ng 'ブランチが消えた'

git checkout -q -b feature
git push -q origin feature >/dev/null 2>&1
git commit -q --amend -m amended --no-verify >/dev/null 2>&1
if git push -f -q origin feature >/dev/null 2>&1; then
	ok '保護外ブランチなら強制 push を通す'
else
	ng '保護外ブランチで誤爆した'
fi

mkdir -p .git/hooks
printf '#!/bin/sh\ntouch "%s/chained"\n' "$TMP" > .git/hooks/pre-commit
chmod +x .git/hooks/pre-commit
# core.hooksPath はここに無い種類の hook を黙って無効化する。受け渡し版で防ぐ。
for h in commit-msg prepare-commit-msg post-commit; do
	printf '#!/bin/sh\ntouch "%s/%s-ran"\n' "$TMP" "$h" > ".git/hooks/$h"
	chmod +x ".git/hooks/$h"
done
echo x > b.txt
git add b.txt
git commit -qm chain >/dev/null 2>&1
[ -f "$TMP/chained" ] && ok 'ローカルの .git/hooks へ委譲する' || ng '委譲されなかった'

for h in commit-msg prepare-commit-msg post-commit; do
	[ -f "$TMP/$h-ran" ] && ok "実装していない $h も殺さず委譲する" \
		|| ng "$h が黙って無効化された"
done

# push-to-checkout は置いてあるだけで updateInstead の作業ツリー更新を奪う。
# 受け渡しだけだと HEAD が進んで作業ツリーが古いまま残った（2026-12-26 の実測）。
# ptc_repo <dir> [branch]: hooksPath と updateInstead を設定した受け側を作る
ptc_repo() {
	git init -q -b "${2:-master}" "$1"
	git -C "$1" config core.hooksPath "$ROOT/githooks"
	git -C "$1" config receive.denyCurrentBranch updateInstead
	git -C "$1" config user.name t
	git -C "$1" config user.email t@example.com
}
ptc_clean() { [ -z "$(git -C "$1" status --porcelain)" ]; }

ptc_repo "$TMP/ptc-dst"
echo one > "$TMP/ptc-dst/f.txt"
git -C "$TMP/ptc-dst" add f.txt
git -C "$TMP/ptc-dst" commit -qm one >/dev/null 2>&1
git clone -q "$TMP/ptc-dst" "$TMP/ptc-src" 2>/dev/null
git -C "$TMP/ptc-src" config user.name t
git -C "$TMP/ptc-src" config user.email t@example.com
echo two > "$TMP/ptc-src/f.txt"
git -C "$TMP/ptc-src" commit -qam two >/dev/null 2>&1
git -C "$TMP/ptc-src" push -q origin master >/dev/null 2>&1
if [ "$(cat "$TMP/ptc-dst/f.txt")" = two ] && ptc_clean "$TMP/ptc-dst"; then
	ok 'push-to-checkout: ローカル hook が無ければ作業ツリーを進める（updateInstead）'
else
	ng 'push-to-checkout: HEAD だけ進んで作業ツリーが古いまま'
fi

echo dirty > "$TMP/ptc-dst/f.txt"
echo three > "$TMP/ptc-src/f.txt"
git -C "$TMP/ptc-src" commit -qam three >/dev/null 2>&1
if git -C "$TMP/ptc-src" push -q origin master >/dev/null 2>&1; then
	ng 'push-to-checkout: 作業ツリーが汚れていても push を通した'
else
	[ "$(git -C "$TMP/ptc-dst" log -1 --format=%s)" = two ] && [ "$(cat "$TMP/ptc-dst/f.txt")" = dirty ] \
		&& ok 'push-to-checkout: 作業ツリーが汚れていれば断り、HEAD も中身も動かさない' \
		|| ng 'push-to-checkout: 断ったのに HEAD か中身が動いた'
fi
git -C "$TMP/ptc-dst" checkout -q -- f.txt

printf '#!/bin/sh\ntouch "%s/ptc-local-ran"\nexit 1\n' "$TMP" > "$TMP/ptc-dst/.git/hooks/push-to-checkout"
chmod +x "$TMP/ptc-dst/.git/hooks/push-to-checkout"
git -C "$TMP/ptc-src" push -q origin master >/dev/null 2>&1
[ -f "$TMP/ptc-local-ran" ] && ok 'push-to-checkout: ローカル hook があればそれに任せる' \
	|| ng 'push-to-checkout: ローカル hook が呼ばれなかった'
HARNESS_RM_REAL=1 /usr/bin/rm -f "$TMP/ptc-dst/.git/hooks/push-to-checkout"

# 空の受け側（HEAD が無い）への最初の push。.53 へリポジトリを移したときの形。
ptc_repo "$TMP/ptc-empty"
git -C "$TMP/ptc-src" push -q "$TMP/ptc-empty" master >/dev/null 2>&1
if [ "$(cat "$TMP/ptc-empty/f.txt" 2>/dev/null)" = three ] && ptc_clean "$TMP/ptc-empty"; then
	ok 'push-to-checkout: HEAD の無い受け側にも作業ツリーを作る'
else
	ng 'push-to-checkout: 空の受け側の作業ツリーが空のまま'
fi

# ---------------------------------------------------------------- prose-lint
section 'prose-lint'

PL="$ROOT/plugins/prose-lint/scripts/prose_lint.py"
mkdir -p "$TMP/pl/doc" "$TMP/pl/fakeyomi/scripts" "$TMP/pl/home/.claude/plugins" "$TMP/pl/doc/.claude"
# 偽の lint: 標準入力を読み、決まった候補を JSON で返す。excess_list は既定で外れるはず。
cat > "$TMP/pl/fakeyomi/scripts/yomiyasu_lint.py" <<'EOF'
import json, sys
sys.stdin.read()
json.dump({"tool_version": "fake", "findings": [
    {"rule": "excess_list", "line": 1, "severity": "warn", "snippet": "リスト行"},
    {"rule": "metaphor_verb", "line": 3, "severity": "warn", "snippet": "静かに壊れます"},
    {"rule": "pause_comma", "line": 5, "severity": "info", "snippet": "これは、"}]}, sys.stdout)
EOF
FAKE="$TMP/pl/fakeyomi/scripts/yomiyasu_lint.py"
printf '# t\n\nデータが静かに壊れます。\n' > "$TMP/pl/doc/note.md"
cp "$TMP/pl/doc/note.md" "$TMP/pl/doc/CLAUDE.md"
cp "$TMP/pl/doc/note.md" "$TMP/pl/doc/.claude/x.md"
cp "$TMP/pl/doc/note.md" "$TMP/pl/doc/note.txt"

# pl <file_path> [env...] -- 残りの引数は env に渡す
pl() {
	f="$1"; shift
	printf '{"tool_name":"Write","cwd":"%s","tool_input":{"file_path":"%s"}}' "$TMP/pl/doc" "$f" \
		| env HOME="$TMP/pl/home" CLAUDE_CONFIG_DIR= "$@" python3 "$PL" 2>/dev/null
}

out=$(pl "$TMP/pl/doc/note.md" PROSE_LINT_YOMIYASU="$FAKE")
ctx=$(printf '%s' "$out" | decode)
contains '候補を返す' 'metaphor_verb' "$ctx"
contains '件数を数える（excess_list を除いて 2 件）' '見直し候補 2 件' "$ctx"
lacks '既定で excess_list を外す' 'excess_list' "$ctx"
contains '件数は利用者の画面にも出す' 'note.md に見直し候補 2 件' "$(printf '%s' "$out" | sysmsg)"
contains '相対パスを cwd で解決する' 'metaphor_verb' "$(pl note.md PROSE_LINT_YOMIYASU="$FAKE" | decode)"
lacks 'ignore_rules で規則を足して外す' 'pause_comma' \
	"$(pl "$TMP/pl/doc/note.md" PROSE_LINT_YOMIYASU="$FAKE" CLAUDE_PLUGIN_OPTION_IGNORE_RULES=pause_comma | decode)"
contains 'max_findings を超えた分は件数だけ' 'ほか 1 件' \
	"$(pl "$TMP/pl/doc/note.md" PROSE_LINT_YOMIYASU="$FAKE" CLAUDE_PLUGIN_OPTION_MAX_FINDINGS=1 | decode)"

empty 'CLAUDE.md は対象外' "$(pl "$TMP/pl/doc/CLAUDE.md" PROSE_LINT_YOMIYASU="$FAKE")"
empty '.claude/ の下は対象外' "$(pl "$TMP/pl/doc/.claude/x.md" PROSE_LINT_YOMIYASU="$FAKE")"
empty '.md 以外は対象外' "$(pl "$TMP/pl/doc/note.txt" PROSE_LINT_YOMIYASU="$FAKE")"
empty 'exclude の glob で外す' \
	"$(pl "$TMP/pl/doc/note.md" PROSE_LINT_YOMIYASU="$FAKE" CLAUDE_PLUGIN_OPTION_EXCLUDE='other.md,note*')"
empty '存在しないファイルは黙る' "$(pl "$TMP/pl/doc/none.md" PROSE_LINT_YOMIYASU="$FAKE")"

# lint の場所は installed_plugins.json の installPath から引く
contains 'yomiyasu が無ければ止めずに理由を出す' 'yomiyasu の lint が見つからない' "$(pl "$TMP/pl/doc/note.md" | sysmsg)"
printf '{"version":2,"plugins":{"yomiyasu@yomiyasu":[{"installPath":"%s/pl/gone","lastUpdated":"2026-12-26"},{"installPath":"%s/pl/fakeyomi","lastUpdated":"2026-12-25"}]}}' \
	"$TMP" "$TMP" > "$TMP/pl/home/.claude/plugins/installed_plugins.json"
contains 'installPath から lint を引く（消えた版は飛ばす）' 'metaphor_verb' "$(pl "$TMP/pl/doc/note.md" | decode)"

printf 'import sys\nsys.stderr.write("boom\\n")\nsys.exit(3)\n' > "$TMP/pl/broken.py"
contains 'lint が落ちたら終了コードと stderr を出す' '終了コード 3' \
	"$(pl "$TMP/pl/doc/note.md" PROSE_LINT_YOMIYASU="$TMP/pl/broken.py" | sysmsg)"
printf 'print("not json")\n' > "$TMP/pl/garbage.py"
contains 'lint の出力が読めなければそう出す' 'JSON として読めない' \
	"$(pl "$TMP/pl/doc/note.md" PROSE_LINT_YOMIYASU="$TMP/pl/garbage.py" | sysmsg)"
python3 -c 'open("'"$TMP"'/pl/doc/big.md","w").write("あ" * 400000)'
contains '大きすぎるファイルはそう出す' 'バイトを超える' "$(pl "$TMP/pl/doc/big.md" PROSE_LINT_YOMIYASU="$FAKE" | sysmsg)"
printf '{"tool_version":"fake","findings":[]}' > "$TMP/pl/none.json"
printf 'import sys\nsys.stdin.read()\nprint(open(sys.argv[0].replace("zero.py","none.json")).read())\n' > "$TMP/pl/zero.py"
empty '候補 0 件なら黙る' "$(pl "$TMP/pl/doc/note.md" PROSE_LINT_YOMIYASU="$TMP/pl/zero.py")"
out=$(printf 'not json' | python3 "$PL" 2>/dev/null); rc=$?
[ "$rc" -eq 0 ] && ok '壊れた入力でも終了コード 0（止めない）' || ng "壊れた入力で rc=$rc"
contains '壊れた入力は黙らずに出す' 'JSON として読めない' "$(printf '%s' "$out" | sysmsg)"

# Edit / MultiEdit では書き換えた行の候補だけを返す。偽の lint は 3 行目と 5 行目に候補を出す。
printf '# t\n平らな行です。\nデータが静かに壊れます。\n\nこれは、試しです。\n' > "$TMP/pl/doc/edit.md"
# ple <tool_input の JSON（file_path は自動で足す）> <tool_name> [env...]
ple() {
	ti="$1"; tn="$2"; shift 2
	python3 -c 'import json,sys; ti=json.loads(sys.argv[1]); ti["file_path"]=sys.argv[3]
print(json.dumps({"tool_name": sys.argv[2], "cwd": sys.argv[4], "tool_input": ti}))' \
		"$ti" "$tn" "$TMP/pl/doc/edit.md" "$TMP/pl/doc" \
		| env HOME="$TMP/pl/home" CLAUDE_CONFIG_DIR= PROSE_LINT_YOMIYASU="$FAKE" "$@" python3 "$PL" 2>/dev/null
}
ctx=$(ple '{"old_string":"x","new_string":"データが静かに壊れます。"}' Edit | decode)
contains 'Edit は書き換えた行の候補を返す' 'metaphor_verb' "$ctx"
lacks 'Edit は書き換えていない行の候補を返さない' 'pause_comma' "$ctx"
contains 'Edit はファイル全体の件数も添える' '書き換えた行に見直し候補 1 件（ファイル全体では 2 件）' "$ctx"
empty '候補の無い行だけを書き換えたら黙る' "$(ple '{"old_string":"x","new_string":"平らな行です。"}' Edit)"
empty '消しただけの Edit は黙る' "$(ple '{"old_string":"x","new_string":""}' Edit)"
contains '書き換えが複数行にまたがっても拾う' '見直し候補 2 件（' \
	"$(ple '{"old_string":"x","new_string":"データが静かに壊れます。\n\nこれは、試しです。"}' Edit | decode)"
contains 'MultiEdit は各編集の行を合わせる' '見直し候補 2 件（' \
	"$(ple '{"edits":[{"old_string":"a","new_string":"データが静かに壊れます。"},{"old_string":"b","new_string":"これは、試しです。"}]}' MultiEdit | decode)"
ctx=$(ple '{"old_string":"x","new_string":"どこにも無い文"}' Edit | decode)
contains 'new_string が見つからなければ全体へ戻す' 'edit.md に見直し候補 2 件' "$ctx"
lacks '全体へ戻したときは「書き換えた行」と書かない' '書き換えた行' "$ctx"
cat > "$TMP/pl/docrule.py" <<'EOF'
import json, sys
sys.stdin.read()
json.dump({"tool_version": "fake", "findings": [
    {"rule": "excess_bold", "line": 3, "severity": "warn", "snippet": "太字数"},
    {"rule": "metaphor_verb", "line": 3, "severity": "warn", "snippet": "壊れます"}]}, sys.stdout)
EOF
ctx=$(ple '{"old_string":"x","new_string":"データが静かに壊れます。"}' Edit PROSE_LINT_YOMIYASU="$TMP/pl/docrule.py" | decode)
lacks 'Edit では文書全体の規則（excess_bold）を返さない' 'excess_bold' "$ctx"
contains 'Edit でも行の規則は返す' 'metaphor_verb' "$ctx"
contains 'Write では文書全体の規則も返す' 'excess_bold' \
	"$(pl "$TMP/pl/doc/edit.md" PROSE_LINT_YOMIYASU="$TMP/pl/docrule.py" | decode)"

# 本物の yomiyasu が入っている機でだけ、実物で 1 件確かめる（CI では入っていない）
real=$(HOME="$REAL_HOME" python3 -c '
import json, os, pathlib
p = pathlib.Path.home() / ".claude/plugins/installed_plugins.json"
try:
    for e in json.loads(p.read_text())["plugins"]["yomiyasu@yomiyasu"]:
        s = pathlib.Path(e["installPath"]) / "scripts/yomiyasu_lint.py"
        if s.is_file():
            print(s); break
except Exception:
    pass
' 2>/dev/null)
if [ -n "$real" ]; then
	contains '実物の yomiyasu で比喩動詞を拾う' 'metaphor_verb' \
		"$(pl "$TMP/pl/doc/note.md" PROSE_LINT_YOMIYASU="$real" | decode)"
else
	printf '  skip  実物の yomiyasu が未導入\n'
fi

# ---------------------------------------------------------------- 保護パターンの整合
section '保護パターンの整合（意図的な重複）'

for pat in '.env' '*.pem' '*.key'; do
	in_git=$(grep -cF -- "$pat" "$ROOT/githooks/_lib.sh")
	in_py=$(grep -cF -- "$pat" "$GUARD/scripts/protected_paths.py")
	if [ "$in_git" -gt 0 ] && [ "$in_py" -gt 0 ]; then
		ok "両層に $pat がある"
	else
		ng "$pat が片方にしかない (git=$in_git py=$in_py)"
	fi
done

# ----------------------------------------------------------------
printf '\n%s\n' '----------------------------------------'
printf '  成功 %d / 失敗 %d\n\n' "$pass" "$fail"
[ "$fail" -eq 0 ] || exit 1
