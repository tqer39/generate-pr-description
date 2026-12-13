# shellcheck shell=bash
# release.sh と release-verify-go.sh が読み込む、期限つきの待機の部品。
# macOS には timeout コマンドがないので、Bash 3.2 で動く監視用のサブシェルで止める。

# deadline_start <秒>: 今から <秒> 後を全体の期限にする。
deadline_start() {
  deadline=$(($(date +%s) + $1))
}

# deadline_remaining: 期限までの残り秒数を出力する（0 以下なら 0）。
deadline_remaining() {
  local left=$((deadline - $(date +%s)))
  [ "${left}" -gt 0 ] || left=0
  echo "${left}"
}

# run_until_deadline <コマンド...>: 期限までの残り時間を上限にコマンドを実行する。
# 上限を超えたらコマンドを、その子孫ごと TERM で止め、5 秒後も残っていれば KILL で止める。
# 上限を超えたときは、コマンドの終了コードによらず 124 を返す。残り時間がなければ実行しない。
# コマンドは set -m で自分のプロセスグループに置き、上限でグループごと止める。子の一覧を取って
# 止める形では、孫（例: スクリプトの中の sleep）が残り、標準エラー出力を握ったまま
# $(...) で呼んだ側を待たせるため。標準出力は一時ファイルに受けてから出す。
# set -m を外した状態では、Bash は後ろで動かすコマンドの標準入力を /dev/null にする。
# set -m の下ではそうならないので、明示して端末の読み取りで止まらないようにする。
run_until_deadline() {
  local left pid watcher out status=0
  left="$(deadline_remaining)"
  [ "${left}" -gt 0 ] || return 124
  out="$(mktemp)"
  set -m
  "$@" </dev/null >"${out}" &
  pid=$!
  set +m
  (sleep "${left}"; : >"${out}.timeout"; kill -TERM -- "-${pid}"; sleep 5; kill -KILL -- "-${pid}") >/dev/null 2>&1 &
  watcher=$!
  wait "${pid}" || status=$?
  if [ -e "${out}.timeout" ]; then
    # 親が TERM で先に終わっても、TERM を無視した子孫が残らないようにする。
    kill -KILL -- "-${pid}" 2>/dev/null || true
    status=124
  fi
  kill "${watcher}" 2>/dev/null || true
  wait "${watcher}" 2>/dev/null || true
  cat "${out}"
  rm -f "${out}" "${out}.timeout"
  return "${status}"
}

# sleep_until_deadline <秒>: 期限を超えない範囲で <秒> 待つ。
sleep_until_deadline() {
  local left
  left="$(deadline_remaining)"
  [ "${left}" -lt "$1" ] || left="$1"
  sleep "${left}"
}
