#!/usr/bin/env bash
# main の HEAD を検証してから tag と GitHub Release を作る、リポジトリに依存しない公開手順。
# tag は ruleset で付け替え・削除できないため、作る前の確認を厚くし、
# 途中で止まったら同じコマンドの再実行で続きから進める。
#
# 使い方: bash <このファイル> vX.Y.Z [--dry-run]
#   通常は mise run release -- vX.Y.Z [--dry-run] から呼ぶ。dev-standards 本体は templates/release/ のものを、
#   repository.yml に release を設定した利用先は .standards/release/ に生成したものを使う。
#
# リポジトリ固有の部分は環境変数で差し替える（mise task の env に書く）。
#   RELEASE_CI_WORKFLOW    確かめる CI のワークフローのファイル名（既定 ci.yml）
#   RELEASE_CI_JOB         成功を求める集約ジョブ名（既定 workflow-result）。jq の式に埋め込むので、
#                          引用符とバックスラッシュを含む名前は扱わない。
#   RELEASE_CI_TIMEOUT     CI の走行中に待つ上限秒数（既定 2700）
#   RELEASE_VERSION_CMD    対象コミット（$1）に埋め込まれた版を X.Y.Z で出力するコマンド。
#                          空なら版の埋め込みを確かめない（tag から版が決まる場合）。
#   RELEASE_PUBLISH_CMD    tag（$1）、前の tag（$2）、コミット（$3）を受けて Release を作るコマンド。
#                          空なら gh release create で作る。既存の release ワークフローを
#                          workflow_dispatch で起動する場合は release-dispatch.sh に差し替える。
#   GH_REPO                GitHub のリポジトリ（owner/name）。空なら origin から決める。
#                          指定したときも origin と同じリポジトリでなければ止まる。
#   RELEASE_VERIFY_CMD     公開後に tag（$1）を受けて利用先からの取得を確かめるコマンド。空なら省く。
#                          Release が作成済みの再開でも実行し、失敗すれば RELEASE_PUBLISH_CMD をもう一度呼ぶ。
#                          そのため RELEASE_PUBLISH_CMD は、Release が作成済みでも残りの手順を流せるようにする。
#   RELEASE_PUBLISH_CMD と RELEASE_VERIFY_CMD には、確かめたリポジトリを GH_REPO として渡す。
#
# macOS 標準の Bash 3.2 でも動かす。Bash 3.2 は UTF-8 の locale で、$name の直後の
# 全角文字の一部を変数名に含めてしまうため、変数は常に ${name} と書く。
# ローカルの tag は作らず、確かめたコミットの SHA を直接 origin の tag として push する。
set -euo pipefail
# shellcheck source=templates/release/release-lib.sh
. "$(cd "$(dirname "$0")" && pwd)/release-lib.sh"

usage() {
  echo "usage: release.sh vX.Y.Z [--dry-run]" >&2
  exit 2
}

tag=""
dry_run=false
for arg in "$@"; do
  case "${arg}" in
    --dry-run) dry_run=true ;;
    -*) usage ;;
    *) [ -z "${tag}" ] || usage; tag="${arg}" ;;
  esac
done
[ -n "${tag}" ] || usage

ci_workflow="${RELEASE_CI_WORKFLOW:-ci.yml}"
ci_job="${RELEASE_CI_JOB:-workflow-result}"
ci_timeout="${RELEASE_CI_TIMEOUT:-2700}"
case "${ci_job}" in
  *\"* | *\\*) echo "release: 中止: RELEASE_CI_JOB に引用符かバックスラッシュがある" >&2; exit 1 ;;
esac
version_cmd="${RELEASE_VERSION_CMD:-}"
publish_cmd="${RELEASE_PUBLISH_CMD:-}"
verify_cmd="${RELEASE_VERIFY_CMD:-}"

fail() {
  echo "release: 中止: $*" >&2
  exit 1
}
info() {
  echo "release: $*"
}

cd "$(git rev-parse --show-toplevel)"

[[ "${tag}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "版は vX.Y.Z の形式で指定する: ${tag}"
version="${tag#v}"

gh auth status >/dev/null 2>&1 || fail "gh が認証されていない（gh auth login）"
# git の origin と gh が操作するリポジトリが食い違うと、確かめていないリポジトリに公開しうる。
# 取得先と送信先は、pushurl、url.<base>.insteadOf・pushInsteadOf の書き換えを反映した URL を
# すべて調べ、1 つでも別のリポジトリなら止める。tag の送信は取り消せないため。
lower() { echo "$1" | tr '[:upper:]' '[:lower:]'; }
repo_of_url() {
  # RELEASE_TEST_REMOTE_URL はテスト専用。ローカルの bare リポジトリを RELEASE_TEST_REMOTE_REPO とみなす。
  if [ -n "${RELEASE_TEST_REMOTE_URL:-}" ] && [ "$1" = "${RELEASE_TEST_REMOTE_URL}" ]; then
    echo "${RELEASE_TEST_REMOTE_REPO:?}"
    return 0
  fi
  echo "$1" | sed -n -E 's#^(https://([^@/]+@)?|ssh://git@|git@)github\.com[:/]([^/]+/[^/]+)$#\3#p' | sed -E 's#(\.git)?/?$##'
}
origin_fetch_urls="$(git remote get-url --all origin)" || fail "origin が設定されていない"
origin_push_urls="$(git remote get-url --push --all origin)" || fail "origin の送信先を取得できない"
repo="${GH_REPO:-}"
for url in ${origin_fetch_urls} ${origin_push_urls}; do
  url_repo="$(repo_of_url "${url}")"
  [ -n "${url_repo}" ] || fail "origin の取得先・送信先に GitHub のリポジトリでない URL がある: ${url}"
  [ -n "${repo}" ] || repo="${url_repo}"
  [ "$(lower "${url_repo}")" = "$(lower "${repo}")" ] ||
    fail "origin の取得先・送信先（${url}）が ${repo} と一致しない（GH_REPO、pushurl、insteadOf・pushInsteadOf を確認する）"
done

# tag は取得しない。dry-run を含めてローカルの tag を作らないため。
git fetch --quiet --no-tags origin main || fail "origin から main を取得できない"

version_tags() {
  git ls-remote --tags --refs origin 'v*' | awk '{ print $2 }' | sed -n 's#^refs/tags/\(v[0-9]*\.[0-9]*\.[0-9]*\)$#\1#p' | sort -V
}

# origin の tag が指すコミットの SHA を出力する。tag がなければ何も出力しない。
# 扱うのはコミットを直接指す軽量 tag だけで、注釈付き tag やコミット以外を指す tag なら失敗する。
# コミットはローカルの tag を作らずに取得する。
remote_tag_commit() {
  local ref="refs/tags/$1" lines sha
  lines="$(git ls-remote --tags origin "${ref}" "${ref}^{}" | awk -v r="${ref}" '$2 == r || $2 == r "^{}"')" ||
    fail "origin の tag を読めない"
  [ -n "${lines}" ] || return 0
  case "${lines}" in
    *"^{}"*) fail "origin の tag $1 は注釈付き tag。コミットを直接指す軽量 tag だけを扱う" ;;
  esac
  sha="$(echo "${lines}" | awk '{ print $1 }')"
  git fetch --quiet --no-tags origin "${ref}" || fail "origin の tag $1 を取得できない"
  [ "$(git cat-file -t "${sha}")" = commit ] || fail "origin の tag $1 がコミット以外（${sha}）を指している"
  echo "${sha}"
}

check_embedded_version() {
  local embedded
  [ -n "${version_cmd}" ] || return 0
  embedded="$(bash -c "${version_cmd}" release "$1")" || fail "埋め込まれた版を読めない（RELEASE_VERSION_CMD）"
  [ "${embedded}" = "${version}" ] || fail "埋め込まれた版が ${embedded:-空}。${version} に上げたコミットを main に push してから実行する"
  info "埋め込まれた版: ${embedded}"
}

# CI ワークフローの push イベントの最新の実行で、集約ジョブが success であることを確かめる。
# 走行中なら待つ。gh の実行時間を含めて、全体で RELEASE_CI_TIMEOUT 秒を上限にする。
check_ci() {
  local sha="$1" run run_id status conclusion
  deadline_start "${ci_timeout}"
  while :; do
    run="$(run_until_deadline gh run list --repo "${repo}" --workflow "${ci_workflow}" --event push --branch main --commit "${sha}" --limit 20 \
      --json databaseId,status,createdAt --jq 'sort_by(.createdAt) | last | select(. != null) | "\(.databaseId) \(.status)"')" ||
      fail "CI の実行を ${ci_timeout} 秒以内に取得できない"
    [ -n "${run}" ] || fail "${sha} に対する CI（${ci_workflow}、push）の実行がない。main へ push したコミットか確認する"
    run_id="${run%% *}"
    status="${run#* }"
    [ "${status}" = completed ] && break
    [ "$(deadline_remaining)" -gt 0 ] || fail "CI（run ${run_id}）が ${ci_timeout} 秒以内に終わらない。終わってから再実行する"
    info "CI（run ${run_id}）が ${status}。終わるまで待つ（残り $(deadline_remaining) 秒）"
    sleep_until_deadline 30
    [ "$(deadline_remaining)" -gt 0 ] || fail "CI（run ${run_id}）が ${ci_timeout} 秒以内に終わらない。終わってから再実行する"
  done
  conclusion="$(run_until_deadline gh run view "${run_id}" --repo "${repo}" --json jobs --jq ".jobs[] | select(.name == \"${ci_job}\") | .conclusion")" ||
    fail "CI（run ${run_id}）の結果を ${ci_timeout} 秒以内に取得できない"
  [ "${conclusion}" = success ] || fail "CI（run ${run_id}）の ${ci_job} が success ではない: ${conclusion:-なし}"
  info "CI: run ${run_id} の ${ci_job} は success"
}

# Release の状態を absent（なし）か published（tag が一致し、draft でも prerelease でもない）で出力する。
# それ以外の状態は正式な公開とみなさず止める。
release_state() {
  local out
  if ! out="$(gh release view "${tag}" --repo "${repo}" --json tagName,isDraft,isPrerelease \
    --jq '"\(.tagName) \(.isDraft) \(.isPrerelease)"' 2>&1)"; then
    case "${out}" in
      *"not found"*) echo absent; return 0 ;;
    esac
    fail "GitHub Release ${tag} の状態を取得できない"
  fi
  [ "${out}" = "${tag} false false" ] ||
    fail "GitHub Release ${tag} が正式に公開されていない（tag・draft・prerelease: ${out}）。GitHub で直してから再実行する"
  echo published
}

# 既定の公開方法。前の tag からのコミット一覧をリリースノートにする。
gh_release_create() {
  local previous="$2" target="$3" previous_commit notes latest_flag=--latest
  notes="$(mktemp)"
  if [ -n "${previous}" ]; then
    previous_commit="$(remote_tag_commit "${previous}")"
    { echo "## 変更"; echo; git log --no-merges --format='- %s (%h)' "${previous_commit}..${target}"; echo; echo "前の版: ${previous}"; } >"${notes}"
  else
    echo "初回の公開。" >"${notes}"
  fi
  [ "$(version_tags | tail -n 1)" = "${tag}" ] || latest_flag=--latest=false
  gh release create "${tag}" --repo "${repo}" --verify-tag --title "${tag}" --notes-file "${notes}" "${latest_flag}"
  rm -f "${notes}"
}

latest="$(version_tags | tail -n 1)"
target="$(remote_tag_commit "${tag}")"

if [ -n "${target}" ]; then
  # tag は push 済み。付け替えられないので、その tag が指すコミットで続きを進める。
  info "${tag} は origin に push 済み（${target}）。続きから進める"
  git merge-base --is-ancestor "${target}" origin/main || fail "origin の tag ${tag} が指す ${target} は origin/main に含まれない"
  check_embedded_version "${target}"
  check_ci "${target}"
else
  # ここから先で tag を作る。作った後は直せないので、すべての確認をここで済ませる。
  if [ -n "${latest}" ]; then
    [ "$(printf '%s\n%s\n' "${latest}" "${tag}" | sort -V | tail -n 1)" = "${tag}" ] || fail "${tag} が最新の tag ${latest} より新しくない"
  fi
  info "版: ${tag}（最新の tag: ${latest:-なし}）"

  branch="$(git branch --show-current)"
  [ "${branch}" = main ] || fail "main ブランチで実行する（現在: ${branch:-detached HEAD}）"
  [ -z "$(git status --porcelain)" ] || fail "作業ツリーに未コミットの変更がある"
  target="$(git rev-parse --verify 'HEAD^{commit}')"
  [ "${target}" = "$(git rev-parse --verify 'origin/main^{commit}')" ] || fail "HEAD が origin/main と一致しない（push または pull する）"
  info "対象コミット: ${target}（main = origin/main）"

  check_embedded_version "${target}"
  check_ci "${target}"
fi

if ${dry_run}; then
  pushed="$(remote_tag_commit "${tag}")"
  if [ -n "${pushed}" ]; then
    info "dry-run: tag は作成済み"
  else
    info "dry-run: tag ${tag} を ${target} に作って push する"
  fi
  # 状態を取得できないときや正式な公開でないときに止まるよう、代入してから比べる。
  state="$(release_state)"
  if [ "${state}" = published ]; then
    info "dry-run: GitHub Release ${tag} は作成済み"
    if [ -n "${verify_cmd}" ] && [ -n "${publish_cmd}" ]; then
      info "dry-run: 公開後の確認（RELEASE_VERIFY_CMD）を実行し、失敗すれば公開（RELEASE_PUBLISH_CMD）をもう一度呼ぶ"
    fi
  else
    info "dry-run: GitHub Release ${tag} を作る"
  fi
  [ -z "${verify_cmd}" ] || info "dry-run: 公開後の確認（RELEASE_VERIFY_CMD）を実行する"
  info "dry-run: 確認だけで終了した。tag と Release は作っていない"
  exit 0
fi

pushed="$(remote_tag_commit "${tag}")"
if [ -z "${pushed}" ]; then
  # ローカルの tag を介さず、確かめたコミットの SHA をそのまま origin の tag にする。
  # 送信先の URL は直前に確かめ直す。URL を直接指定しても同じ書き換えがかかるため、送信は origin へ行う。
  [ "$(git remote get-url --push --all origin)" = "${origin_push_urls}" ] || fail "origin の送信先が確認後に変わった"
  # push.followTags が有効でも、指定した tag のほかは送らない。
  git push --no-follow-tags origin "${target}:refs/tags/${tag}"
  info "tag ${tag} を push した"
  pushed="$(remote_tag_commit "${tag}")"
fi
# 確認の後に別の実行が同じ tag を別のコミットへ作っていたら、確認していないコミットを公開しない。
[ "${pushed}" = "${target}" ] || fail "origin の tag ${tag} が確認したコミット ${target} ではなく ${pushed:-なし} を指している"

# 差し替えたコマンドの gh も、確かめたリポジトリを操作するようにする。
export GH_REPO="${repo}"

publish() {
  local previous
  previous="$(version_tags | awk -v t="${tag}" '$0 == t { print prev; exit } { prev = $0 }')"
  if [ -n "${publish_cmd}" ]; then
    bash -c "${publish_cmd}" release "${tag}" "${previous}" "${target}"
  else
    gh_release_create "${tag}" "${previous}" "${target}"
  fi
  state="$(release_state)"
  [ "${state}" = published ] || fail "GitHub Release ${tag} を確認できない。作成を待ってから再実行する"
}

verify() {
  [ -z "${verify_cmd}" ] || bash -c "${verify_cmd}" release "${tag}"
}

# 公開の確認が失敗したときの案内。再実行すれば、確認が失敗する間は公開をもう一度呼ぶ。
verify_or_fail() {
  verify && return 0
  if [ -n "${publish_cmd}" ]; then
    fail "公開後の確認（RELEASE_VERIFY_CMD）が失敗した。原因を直すか反映を待ってから、同じ版で再実行する（mise run release -- ${tag}）。再実行では、確認が失敗する間は公開（RELEASE_PUBLISH_CMD）をもう一度呼ぶ"
  fi
  fail "公開後の確認（RELEASE_VERIFY_CMD）が失敗した。原因を直すか反映を待ってから、同じ版で再実行する（mise run release -- ${tag}）"
}

state="$(release_state)"
if [ "${state}" = published ]; then
  info "GitHub Release ${tag} は作成済み"
  # Release を作った後で公開の手順が失敗した版を、公開済みとして終えない。確認が通れば公開を呼ばない。
  # 公開をもう一度呼んでも、tag は付け替えず、確かめたコミットの tag の上で動かす。
  if ! verify; then
    [ -n "${publish_cmd}" ] ||
      fail "公開後の確認（RELEASE_VERIFY_CMD）が失敗した。既定の公開（gh release create）は作成済みの Release をやり直せないので、GitHub で直してから再実行する"
    info "公開後の確認が失敗した。公開（RELEASE_PUBLISH_CMD）をもう一度呼んで、残りの手順を流す"
    publish
    verify_or_fail
  fi
else
  publish
  info "GitHub Release ${tag} を作った"
  verify_or_fail
fi
info "${tag} の公開を確かめた"
