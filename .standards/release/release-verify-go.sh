#!/usr/bin/env bash
# Go module の公開後の確認。release.sh の RELEASE_VERIFY_CMD から呼ぶ。
# proxy.golang.org の @v/<tag>.info が 200 になり、パッケージを指定したときは、利用先と同じ取得経路の
# go run <package>@<tag> version が版を出力することを確かめる。反映待ちは再試行する。
# 版を ldflags で埋め込むなど、go run では版が出ないリポジトリはパッケージを省き、proxy だけを確かめる。
#
# 使い方: bash release-verify-go.sh vX.Y.Z [<module 内のパッケージ（例: cmd/dev-standards）>]
# 環境変数: RELEASE_PROXY_TIMEOUT  反映を待つ上限秒数（既定 900）。curl と go の実行時間を含む。
set -euo pipefail
# shellcheck source=templates/release/release-lib.sh
. "$(cd "$(dirname "$0")" && pwd)/release-lib.sh"

[ "$#" -eq 1 ] || [ "$#" -eq 2 ] || { echo "usage: release-verify-go.sh vX.Y.Z [<package>]" >&2; exit 2; }
tag="$1"
version="${tag#v}"
cd "$(git rev-parse --show-toplevel)"
module="$(sed -n 's/^module \(.*\)$/\1/p' go.mod)"
[ -n "${module}" ] || { echo "release: 中止: go.mod から module を読めない" >&2; exit 1; }
package=""
[ -z "${2:-}" ] || package="${module}/$2"
timeout="${RELEASE_PROXY_TIMEOUT:-900}"

info() {
  echo "release: $*"
}

deadline_start "${timeout}"
# mise の shim は作業ディレクトリで版を選ぶので、移動前に Go の実体を決める。これも期限の中で行う。
goroot="$(run_until_deadline go env GOROOT)" || {
  echo "release: 中止: Go の場所を ${timeout} 秒以内に決められない" >&2
  exit 1
}
goexe="${goroot}/bin/go"

wait_or_fail() {
  if [ "$(deadline_remaining)" -le 0 ]; then
    echo "release: 中止: $1 が ${timeout} 秒以内に確認できない。時間をおいて再実行する" >&2
    exit 1
  fi
  info "$1 を待つ（残り $(deadline_remaining) 秒）"
  sleep_until_deadline 15
}

until run_until_deadline curl -fsS -o /dev/null "https://proxy.golang.org/${module}/@v/${tag}.info" 2>/dev/null; do
  wait_or_fail "proxy.golang.org の @v/${tag}.info"
done
info "proxy.golang.org: @v/${tag}.info は 200"
[ -n "${package}" ] || exit 0

dir="$(mktemp -d)"
trap 'rm -rf "${dir}"' EXIT
while :; do
  # go が失敗したときは、出力に版が含まれていても成功としない。
  if out="$(cd "${dir}" && run_until_deadline env GOFLAGS= GOPROXY=https://proxy.golang.org GOPRIVATE= GONOPROXY= GONOSUMDB= \
    "${goexe}" run "${package}@${tag}" version 2>/dev/null)"; then
    case " ${out} " in
      *" ${version} "*) break ;;
    esac
  fi
  wait_or_fail "go run ${package}@${tag} version の ${version}"
done
info "go run: ${out}"
