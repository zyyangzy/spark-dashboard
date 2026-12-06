#!/bin/bash
# Spark Dashboard 的 Claude Code / Codex 启动器（本机与远程服务器共用，远程放在 <base>/agents/）。
# 用 bash -i 运行，以加载 ~/.bashrc 里的 PATH、CODEX_HOME 等。
#   agent-launch.sh status [claude_bin] [codex_bin]       输出一行 JSON：版本、登录状态、会话
#   agent-launch.sh run <tool> <session> <cwd> [bin]     在 tmux 会话里运行（已存在则接上）
#     tool = claude | codex | codex-login
# 会话名统一加 ag- 前缀，关掉网页后会话继续运行。

find_bin() {  # <claude|codex> [手动指定的路径]
  if [ -n "$2" ] && [ -x "$2" ]; then echo "$2"; return; fi
  local p; p=$(command -v "$1" 2>/dev/null)
  if [ -n "$p" ]; then echo "$p"; return; fi
  # VS Code 插件自带的程序（插件更新后路径会变，取版本号最大的）
  local roots="$HOME/.vscode-server $HOME/.vscode-server/.vscode-server /scratch/$USER/.vscode-server /scratch/$USER/.vscode-server/.vscode-server"
  local pat
  [ "$1" = agy ] && return   # Antigravity CLI 只认 PATH 里的 agy
  if [ "$1" = claude ]; then pat="extensions/anthropic.claude-code-*/resources/native-binary/claude"
  else pat="extensions/openai.chatgpt-*/bin/linux-*/codex"; fi
  for r in $roots; do ls -d $r/$pat 2>/dev/null; done | sort -V | tail -1
}

json_str() { printf '"%s"' "$(printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g')"; }

if [ "$1" = status ]; then
  cb=$(find_bin claude "$2"); xb=$(find_bin codex "$3")
  cv=$([ -n "$cb" ] && timeout 20 "$cb" --version 2>/dev/null | head -1)
  xv=$([ -n "$xb" ] && timeout 20 "$xb" --version 2>/dev/null | head -1)
  cdir=${CLAUDE_CONFIG_DIR:-$HOME/.claude}; xdir=${CODEX_HOME:-$HOME/.codex}
  cl=false; { [ -s "$cdir/.credentials.json" ] || [ -n "${ANTHROPIC_API_KEY:-}" ]; } && cl=true
  xl=false; { [ -s "$xdir/auth.json" ] || [ -n "${OPENAI_API_KEY:-}" ]; } && xl=true
  sess=$(tmux ls -F '#{session_name}|#{session_created}|#{session_attached}|#{pane_current_path}' 2>/dev/null | grep '^ag-' |
         while IFS='|' read -r n c a p; do printf '{"name":%s,"created":%s,"attached":%s,"cwd":%s},' \
           "$(json_str "$n")" "${c:-0}" "${a:-0}" "$(json_str "$p")"; done)
  printf '@@SPARK@@{"arch":%s,"home":%s,"claude":{"path":%s,"version":%s,"logged_in":%s},' \
    "$(json_str "$(uname -m)")" "$(json_str "$HOME")" "$(json_str "$cb")" "$(json_str "$cv")" "$cl"
  printf '"codex":{"path":%s,"version":%s,"logged_in":%s},"sessions":[%s]}\n' \
    "$(json_str "$xb")" "$(json_str "$xv")" "$xl" "${sess%,}"
  exit 0
fi

# SPARK_SET="CLAUDE_CONFIG_DIR=/path" 或 "CODEX_HOME=/path"：选用某个账户（在 ~/.bashrc 之后生效，覆盖其中的设置）
case ${SPARK_SET%%=*} in
  CLAUDE_CONFIG_DIR|CODEX_HOME) export "${SPARK_SET/#*=\~/${SPARK_SET%%=*}=$HOME}" ;;
  AGY_HOME)  # Antigravity 的登录令牌默认存在系统钥匙串 / ~/.config/antigravity（整个用户共用）：
    # 非默认账户改存文件，放在账户自己的 XDG_CONFIG_HOME 里；其余 ~/.config 内容软链接过去，agent 运行的命令不受影响
    d=${SPARK_SET#AGY_HOME=}; d=${d/#\~/$HOME}; x="$d/xdg"; mkdir -p "$x/antigravity"
    for f in "${XDG_CONFIG_HOME:-$HOME/.config}"/* "${XDG_CONFIG_HOME:-$HOME/.config}"/.[!.]*; do
      n=${f##*/}; [ -e "$f" ] && [ "$n" != antigravity ] && [ ! -e "$x/$n" ] && ln -s "$f" "$x/$n"
    done
    export XDG_CONFIG_HOME="$x" AGY_CLI_FORCE_FILE_TOKEN_STORAGE=true ;;
esac
unset SPARK_SET

if [ "$1" = exec ]; then  # exec <claude|codex|agy> <cwd> <bin> -- 参数...：给 Spark Agents 界面用（stdio 协议）
  tool=$2; b=$(find_bin "$2" "$4"); cwd=${3/#\~/$HOME}; shift 5
  [ -n "$b" ] || { echo "{\"type\":\"spark_error\",\"message\":\"not found on $(hostname)\"}"; exit 1; }
  cd "$cwd" 2>/dev/null || { echo "{\"type\":\"spark_error\",\"message\":\"folder not found: $cwd\"}"; exit 1; }
  [ "$tool" = claude ] && export CLAUDE_CODE_ENABLE_SDK_FILE_CHECKPOINTING=1   # 回退时能连文件一起恢复（rewind_files）
  echo "{\"type\":\"spark_pid\",\"pid\":$$}"   # exec 后进程号不变：用于识别是不是自己持有 Codex 会话锁
  exec "$b" "$@"
fi

if [ "$1" = codex-lock ]; then  # codex-lock <threadId> [kill <不能结束的 pid>]：谁占着这个 Codex 会话（只看自己的进程）
  L=${CODEX_HOME:-$HOME/.codex}/thread-writer-locks/$2.lock
  L=$(readlink -f "$L")   # /proc/*/fd 里是真实路径（CODEX_HOME 可能经过软链接，如 01 的 /scratch -> /data）
  holders() {
    [ -e "$L" ] || return
    for p in $(pgrep -u "$(id -u)" -f codex); do   # 只看 codex 相关进程，大机器上扫全部进程太慢
      for fd in /proc/$p/fd/*; do [ "$(readlink "$fd" 2>/dev/null)" = "$L" ] && { echo "$p"; break; }; done
    done
  }
  hs=$(holders)
  if [ "$3" = kill ]; then
    for p in $hs; do [ "$p" = "$4" ] || kill "$p" 2>/dev/null; done
    for i in 1 2 3 4 5 6; do hs=$(holders | grep -vx "${4:-x}"); [ -z "$hs" ] && break; sleep 1; done
    for p in $hs; do kill -9 "$p" 2>/dev/null; done; sleep 1; hs=$(holders)
  fi
  out=""
  for p in $hs; do
    s=$(ps -o etimes= -p "$p" 2>/dev/null | tr -d ' ')
    out="$out{\"pid\":$p,\"cmd\":$(json_str "$(tr '\0' ' ' < /proc/$p/cmdline 2>/dev/null | cut -c1-300)"),\"secs\":${s:-0}},"
  done
  echo "@@SPARK@@{\"holders\":[${out%,}]}"
  exit 0
fi

[ "$1" = run ] || { echo "usage: $0 status|run|exec ..." >&2; exit 2; }
tool=$2 sess=$3 cwd=$4 bin=$5
case $tool in
  claude) b=$(find_bin claude "$bin"); args=() ;;
  codex) b=$(find_bin codex "$bin"); args=()
    # VS Code 插件自带的 codex 默认要连插件的后台服务，单独运行需要 --no-daemon
    case $b in */extensions/openai.chatgpt-*) args=(--no-daemon) ;; esac ;;
  codex-login) b=$(find_bin codex "$bin"); args=(login --device-auth) ;;
  # 继续以前的对话（弹出历史会话列表；Claude 的历史按工作目录区分）
  claude-resume) b=$(find_bin claude "$bin"); args=(--resume) ;;
  codex-resume) b=$(find_bin codex "$bin"); args=(resume)
    case $b in */extensions/openai.chatgpt-*) args=(--no-daemon resume) ;; esac ;;
  shell) b=$(command -v bash); args=(-l) ;;   # 面板「终端」选项卡：普通登录 shell
  *) echo "unknown tool $tool"; exit 2 ;;
esac
if [ -z "$b" ]; then
  echo "${tool%-login} not found on $(hostname). Install it or set its path in the dashboard."
  read -r -p "Press Enter to close."; exit 1
fi
cwd=${cwd/#\~/$HOME}
cd "$cwd" 2>/dev/null || { echo "folder $cwd not found, using $HOME"; cd "$HOME"; }
command -v tmux >/dev/null || exec "$b" "${args[@]}"   # 没有 tmux 时直接运行（不能后台保留）
name=${tool%%-*}
inner="$(printf '%q ' "$b" "${args[@]}"); echo; echo '[$name exited - this shell stays open; type exit to end the session]'; exec bash -i"
[ "$tool" = shell ] && inner="exec bash -l"
s="ag-$sess"
if ! tmux has-session -t "=$s" 2>/dev/null; then
  # 回滚行数只对之后新建的窗格生效：先建占位窗口、设好会话选项，再开真正的窗口
  tmux new-session -d -s "$s" -n spark-init -c "$PWD"
  tmux set-option -t "$s" history-limit 100000 >/dev/null
  tmux set-option -t "$s" mouse on >/dev/null   # 滚轮翻看历史输出
  [ "$tool" = shell ] && tmux set-option -t "$s" status off >/dev/null   # 标签页由面板管理，不显示 tmux 状态栏
  tmux new-window -t "$s" -c "$PWD" "bash -ic $(printf %q "$inner")"
  tmux kill-window -t "$s:spark-init"
fi
exec tmux attach-session -t "=$s"
