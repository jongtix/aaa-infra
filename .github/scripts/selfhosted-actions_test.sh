#!/usr/bin/env bash
# =============================================================================
# selfhosted-actions.sh 유닛테스트 — 순수 bash assert 하네스(.github/deploy/lib_test.sh 관례)
# =============================================================================
# 사용:
#   bash .github/scripts/selfhosted-actions_test.sh
#
# 픽스처 워크플로·픽스처 PR diff로 자동 병합 판정 표 전체를 검증하고(SPEC-INFRA-CVE-SCAN-005
# plan.md T8 (가)~(타)), 실제 .github/workflows에 대한 파생 드라이런과
# dependabot-auto-merge.yml 구조를 정적으로 단언한다. gh는 스텁으로 대신한다.
# 픽스처의 action 이름은 실제 저장소와 무관한 가상의 이름(owner-a/action-a 등)이다.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
# shellcheck source=./selfhosted-actions.sh
source "$SCRIPT_DIR/selfhosted-actions.sh"

PASS=0
FAIL=0
CURRENT_TEST=""

fail() {
  echo "  [FAIL] $CURRENT_TEST: $1"
  FAIL=$((FAIL + 1))
}

pass() {
  echo "  [PASS] $CURRENT_TEST"
  PASS=$((PASS + 1))
}

assert_eq() {
  local expected="$1" actual="$2" msg="${3:-}"
  if [ "$expected" = "$actual" ]; then
    return 0
  fi
  fail "expected [$expected] got [$actual] $msg"
  return 1
}

assert_contains() {
  local haystack="$1" needle="$2" msg="${3:-}"
  case "$haystack" in
    *"$needle"*) return 0 ;;
  esac
  fail "expected haystack to contain [$needle] $msg :: haystack=[$haystack]"
  return 1
}

assert_not_contains() {
  local haystack="$1" needle="$2" msg="${3:-}"
  case "$haystack" in
    *"$needle"*)
      fail "expected haystack NOT to contain [$needle] $msg"
      return 1
      ;;
  esac
  return 0
}

run_test() {
  CURRENT_TEST="$1"
  local before_fail=$FAIL
  "$1"
  if [ "$FAIL" -eq "$before_fail" ]; then
    pass
  fi
}

SHA40=0123456789abcdef0123456789abcdef01234567

new_tmp() {
  mktemp -d "${TMPDIR:-/tmp}/sha-test.XXXXXX"
}

# 판정 출력에서 key 값을 뽑는다.
out_value() {
  printf '%s\n' "$1" | sed -n "s/^$2=//p"
}

# -----------------------------------------------------------------------------
# 픽스처 — base 워크플로 세트
#   action A: self-hosted job만 참조
#   action B: self-hosted job과 hosted job 양쪽이 참조
#   action C: hosted job만 참조
# -----------------------------------------------------------------------------

write_base_workflows() {
  local dir="$1"
  mkdir -p "$dir"
  cat > "$dir/nas.yml" <<EOF
on:
  workflow_run:
    workflows: ["X"]
    types: [completed]
jobs:
  deploy:
    runs-on: self-hosted
    steps:
      - uses: owner-a/action-a@${SHA40} # v1
      - uses: owner-b/action-b@${SHA40}
      - run: echo hi
EOF
  cat > "$dir/hosted.yaml" <<EOF
on: [push]
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - uses: owner-b/action-b@${SHA40}
      - uses: owner-c/action-c/sub/path@${SHA40}
EOF
}

# pr_file <jsonl> <filename> [patch]  — patch를 생략하면 patch 필드 없는 항목을 만든다.
pr_file() {
  if [ $# -ge 3 ]; then
    jq -cn --arg f "$2" --arg p "$3" '{filename: $f, patch: $p}' >> "$1"
  else
    jq -cn --arg f "$2" '{filename: $f}' >> "$1"
  fi
}

uses_patch() {
  # uses_patch <owner/repo>  → Dependabot 형태의 uses 줄 갱신 patch
  printf '@@ -5,7 +5,7 @@ jobs:\n     steps:\n-      - uses: %s@%s # v1\n+      - uses: %s@%s # v2\n       - run: echo hi' \
    "$1" "$SHA40" "$1" "fedcba9876543210fedcba9876543210fedcba98"
}

new_input() {
  local tmp
  tmp=$(new_tmp)
  write_base_workflows "$tmp/workflows"
  : > "$tmp/pr-files.jsonl"
  printf '%s' "$tmp"
}

# -----------------------------------------------------------------------------
# (가)~(마) 기본 판정
# -----------------------------------------------------------------------------

test_selfhosted_only_action_update_is_human_review() {
  local in out
  in=$(new_input)
  pr_file "$in/pr-files.jsonl" ".github/workflows/nas.yml" "$(uses_patch owner-a/action-a)"
  out=$(sha_decide "$in")
  assert_eq "human-review" "$(out_value "$out" decision)"
  assert_eq "selfhosted-action" "$(out_value "$out" reasons)"
  assert_eq "owner-a/action-a" "$(out_value "$out" names)"
  rm -rf "$in"
}

test_action_shared_by_selfhosted_and_hosted_is_human_review() {
  local in out
  in=$(new_input)
  pr_file "$in/pr-files.jsonl" ".github/workflows/nas.yml" "$(uses_patch owner-b/action-b)"
  pr_file "$in/pr-files.jsonl" ".github/workflows/hosted.yaml" "$(uses_patch owner-b/action-b)"
  out=$(sha_decide "$in")
  assert_eq "human-review" "$(out_value "$out" decision)"
  assert_eq "selfhosted-action" "$(out_value "$out" reasons)"
  assert_eq "owner-b/action-b" "$(out_value "$out" names)"
  rm -rf "$in"
}

test_hosted_only_action_update_is_auto_merge() {
  local in out
  in=$(new_input)
  pr_file "$in/pr-files.jsonl" ".github/workflows/hosted.yaml" "$(uses_patch owner-c/action-c/sub/path)"
  out=$(sha_decide "$in")
  assert_eq "auto-merge" "$(out_value "$out" decision)"
  assert_eq "" "$(out_value "$out" reasons)"
  rm -rf "$in"
}

test_grouped_update_with_one_selfhosted_action_is_human_review() {
  local in out
  in=$(new_input)
  pr_file "$in/pr-files.jsonl" ".github/workflows/nas.yml" "$(uses_patch owner-a/action-a)"
  pr_file "$in/pr-files.jsonl" ".github/workflows/hosted.yaml" "$(uses_patch owner-c/action-c/sub/path)"
  out=$(sha_decide "$in")
  assert_eq "human-review" "$(out_value "$out" decision)"
  assert_eq "owner-a/action-a" "$(out_value "$out" names)" "only the self-hosted action is named"
  rm -rf "$in"
}

test_compose_image_update_is_auto_merge() {
  local in out
  in=$(new_input)
  pr_file "$in/pr-files.jsonl" "docker-compose.yml" "$(printf '@@ -1,3 +1,3 @@\n-    image: example/x:1\n+    image: example/x:2')"
  out=$(sha_decide "$in")
  assert_eq "auto-merge" "$(out_value "$out" decision)"
  rm -rf "$in"
}

# -----------------------------------------------------------------------------
# (바) 입력 오류 → undetermined (fail-closed)
# -----------------------------------------------------------------------------

assert_undetermined() {
  local out="$1" detail_part="$2"
  assert_eq "human-review" "$(out_value "$out" decision)" "decision"
  assert_contains "$(out_value "$out" reasons)" "undetermined" "reason code"
  assert_contains "$(out_value "$out" detail)" "$detail_part" "detail"
}

test_no_workflow_files_is_undetermined() {
  local in out
  in=$(new_input)
  rm -f "$in"/workflows/*
  pr_file "$in/pr-files.jsonl" "docker-compose.yml" "$(printf '@@\n-image: a:1\n+image: a:2')"
  out=$(sha_decide "$in")
  assert_undetermined "$out" "워크플로 파일 없음"
  rm -rf "$in"
}

test_unparsable_workflow_is_undetermined() {
  local in out
  in=$(new_input)
  printf 'jobs: [unclosed\n  - : :\n' > "$in/workflows/broken.yml"
  pr_file "$in/pr-files.jsonl" "docker-compose.yml" "$(printf '@@\n-image: a:1\n+image: a:2')"
  out=$(sha_decide "$in")
  assert_undetermined "$out" "워크플로 파일 해석 실패"
  rm -rf "$in"
}

test_fetch_error_is_undetermined() {
  local in out
  in=$(new_input)
  printf 'base 브랜치 조회 실패\n' > "$in/fetch-error"
  pr_file "$in/pr-files.jsonl" "docker-compose.yml" "$(printf '@@\n-image: a:1\n+image: a:2')"
  out=$(sha_decide "$in")
  assert_undetermined "$out" "base 브랜치 조회 실패"
  rm -rf "$in"
}

test_missing_decision_script_reported_by_fetch_is_undetermined() {
  local in out
  in=$(new_input)
  printf '판정 스크립트 없음\n' > "$in/fetch-error"
  pr_file "$in/pr-files.jsonl" "docker-compose.yml" "$(printf '@@\n-image: a:1\n+image: a:2')"
  out=$(sha_decide "$in")
  assert_undetermined "$out" "판정 스크립트 없음"
  rm -rf "$in"
}

test_missing_pr_file_list_is_undetermined() {
  local in in2 out
  in=$(new_input)
  rm -f "$in/pr-files.jsonl"
  out=$(sha_decide "$in")
  assert_undetermined "$out" "PR 파일 목록 없음"
  in2=$(new_input)
  out=$(sha_decide "$in2")
  assert_undetermined "$out" "PR 파일 목록 없음"
  rm -rf "$in" "$in2"
}

test_missing_yaml_parser_is_undetermined() {
  local in out
  in=$(new_input)
  pr_file "$in/pr-files.jsonl" "docker-compose.yml" "$(printf '@@\n-image: a:1\n+image: a:2')"
  out=$(SELFHOSTED_YAML_PARSER=/nonexistent/yaml-parser sha_decide "$in")
  assert_undetermined "$out" "YAML 파서 없음"
  rm -rf "$in"
}

# -----------------------------------------------------------------------------
# (사) .github 변경 파일의 patch 문제 → undetermined
# -----------------------------------------------------------------------------

test_github_file_without_patch_is_undetermined() {
  local in out
  in=$(new_input)
  pr_file "$in/pr-files.jsonl" ".github/workflows/nas.yml"
  out=$(sha_decide "$in")
  assert_undetermined "$out" "patch 없는 변경 파일"
  rm -rf "$in"
}

test_github_change_without_uses_line_is_undetermined() {
  local in out
  in=$(new_input)
  pr_file "$in/pr-files.jsonl" ".github/workflows/nas.yml" "$(printf '@@ -1,2 +1,2 @@\n-      - run: echo a\n+      - run: echo b')"
  out=$(sha_decide "$in")
  assert_undetermined "$out" "uses 변경 없는 .github 변경"
  rm -rf "$in"
}

test_unreadable_uses_value_is_undetermined() {
  local in out v
  for v in './local-action' 'docker://alpine:3' '""' 'not-an-owner-repo'; do
    in=$(new_input)
    pr_file "$in/pr-files.jsonl" ".github/workflows/nas.yml" "$(printf '@@\n-      - uses: owner-a/action-a@%s\n+      - uses: %s' "$SHA40" "$v")"
    out=$(sha_decide "$in")
    assert_undetermined "$out" "owner/repo로 읽히지 않는 uses 값" "value=$v"
    rm -rf "$in"
  done
}

# -----------------------------------------------------------------------------
# (아) runs-on 분류
# -----------------------------------------------------------------------------

# classify_case <runs-on YAML 조각> → 그 job만 action Z를 참조할 때 Z 갱신 PR의 판정
classify_case() {
  local runs_on_line="$1" in out
  in=$(new_input)
  cat > "$in/workflows/case.yml" <<EOF
on: [push]
jobs:
  probe:
${runs_on_line}
    steps:
      - uses: owner-z/action-z@${SHA40}
EOF
  pr_file "$in/pr-files.jsonl" ".github/workflows/case.yml" "$(uses_patch owner-z/action-z)"
  out=$(sha_decide "$in")
  rm -rf "$in"
  out_value "$out" decision
}

test_runs_on_hosted_literal_forms_count_as_hosted() {
  assert_eq "auto-merge" "$(classify_case '    runs-on: ubuntu-latest')" "ubuntu-latest string"
  assert_eq "auto-merge" "$(classify_case '    runs-on: [ubuntu-24.04, ubuntu-22.04]')" "list of hosted labels"
  assert_eq "auto-merge" "$(classify_case '    runs-on: windows-2022')" "windows label"
  assert_eq "auto-merge" "$(classify_case '    runs-on: macos-14')" "macos label"
}

test_runs_on_other_forms_count_as_selfhosted() {
  assert_eq "human-review" "$(classify_case '    runs-on: self-hosted')" "self-hosted string"
  assert_eq "human-review" "$(classify_case '    runs-on: [self-hosted, linux]')" "list with self-hosted"
  assert_eq "human-review" "$(classify_case '    runs-on: [Linux, X64]')" "label-only list"
  assert_eq "human-review" "$(classify_case '    runs-on: [ubuntu-latest, gpu]')" "mixed list"
  assert_eq "human-review" "$(classify_case "    runs-on: \${{ inputs.x && 'other' || 'self-hosted' }}")" "expression with self-hosted literal"
  assert_eq "human-review" "$(classify_case '    runs-on: ${{ matrix.os }}')" "expression without self-hosted literal"
  assert_eq "human-review" "$(classify_case "    runs-on: \${{ 'ubuntu-latest' }}")" "expression yielding a hosted label"
  assert_eq "human-review" "$(classify_case "$(printf '    runs-on:\n      group: g\n      labels: [ubuntu-latest]')")" "mapping"
  assert_eq "human-review" "$(classify_case '    timeout-minutes: 5')" "no runs-on"
}

undetermined_construct_case() {
  local job_yaml="$1" in out
  in=$(new_input)
  printf 'on: [push]\njobs:\n%s\n' "$job_yaml" > "$in/workflows/case.yml"
  pr_file "$in/pr-files.jsonl" "docker-compose.yml" "$(printf '@@\n-image: a:1\n+image: a:2')"
  out=$(sha_decide "$in")
  rm -rf "$in"
  printf '%s' "$out"
}

test_undeterminable_constructs_are_undetermined() {
  local out
  out=$(undetermined_construct_case "  call:
    uses: owner-r/repo/.github/workflows/x.yml@${SHA40}")
  assert_undetermined "$out" "재사용 워크플로 호출"
  out=$(undetermined_construct_case "  local:
    runs-on: self-hosted
    steps:
      - uses: ./.github/actions/local")
  assert_undetermined "$out" "self-hosted job의 로컬 action"
  out=$(undetermined_construct_case "  dock:
    runs-on: [Linux, X64]
    steps:
      - uses: docker://alpine:3")
  assert_undetermined "$out" "self-hosted job의 docker 스텝"
  out=$(undetermined_construct_case "  ctr:
    runs-on: self-hosted
    container: alpine:3
    steps:
      - run: true")
  assert_undetermined "$out" "self-hosted job의 container"
  out=$(undetermined_construct_case "  svc:
    runs-on: self-hosted
    services:
      db:
        image: example/db:1
    steps:
      - run: true")
  assert_undetermined "$out" "self-hosted job의 services"
  # hosted job 안의 로컬 action·container는 판정 불가가 아니다.
  out=$(undetermined_construct_case "  hostedlocal:
    runs-on: ubuntu-latest
    container: alpine:3
    steps:
      - uses: ./.github/actions/local")
  assert_eq "auto-merge" "$(out_value "$out" decision)" "hosted job constructs are fine"
}

test_empty_selfhosted_set_is_undetermined() {
  local in out
  in=$(new_input)
  rm -f "$in/workflows/nas.yml"
  pr_file "$in/pr-files.jsonl" ".github/workflows/hosted.yaml" "$(uses_patch owner-c/action-c/sub/path)"
  out=$(sha_decide "$in")
  assert_undetermined "$out" "self-hosted job 없음"
  rm -rf "$in"
}

# -----------------------------------------------------------------------------
# (자)(차)(카)
# -----------------------------------------------------------------------------

test_automerge_workflow_change_is_workflow_file() {
  local in out
  in=$(new_input)
  pr_file "$in/pr-files.jsonl" ".github/workflows/dependabot-auto-merge.yml" "$(uses_patch owner-c/action-c/sub/path)"
  out=$(sha_decide "$in")
  assert_eq "human-review" "$(out_value "$out" decision)"
  assert_eq "workflow-file" "$(out_value "$out" reasons)"
  rm -rf "$in"
}

test_names_match_regardless_of_whitespace_quotes_comments_case() {
  local in out
  in=$(new_input)
  pr_file "$in/pr-files.jsonl" ".github/workflows/nas.yml" "$(printf '@@\n-      - uses:    "Owner-A/Action-A@%s"   # v1\n+    -   uses: '"'"'OWNER-A/action-a@%s'"'"'  # v2' "$SHA40" "$SHA40")"
  out=$(sha_decide "$in")
  assert_eq "human-review" "$(out_value "$out" decision)"
  assert_eq "owner-a/action-a" "$(out_value "$out" names)"
  rm -rf "$in"
  # base 쪽 표기의 대소문자도 무시한다.
  in=$(new_input)
  sed -i.bak 's#owner-a/action-a#OWNER-A/Action-A#' "$in/workflows/nas.yml"
  rm -f "$in/workflows/nas.yml.bak"
  pr_file "$in/pr-files.jsonl" ".github/workflows/nas.yml" "$(uses_patch owner-a/action-a)"
  out=$(sha_decide "$in")
  assert_eq "owner-a/action-a" "$(out_value "$out" names)" "base-side case"
  rm -rf "$in"
}

test_multiple_reasons_are_all_reported() {
  local in out
  in=$(new_input)
  pr_file "$in/pr-files.jsonl" ".github/workflows/nas.yml" "$(uses_patch owner-a/action-a)"
  pr_file "$in/pr-files.jsonl" ".github/workflows/dependabot-auto-merge.yml" "$(uses_patch owner-c/action-c)"
  pr_file "$in/pr-files.jsonl" ".github/workflows/hosted.yaml"
  out=$(sha_decide "$in")
  assert_eq "human-review" "$(out_value "$out" decision)"
  assert_eq "selfhosted-action,workflow-file,undetermined" "$(out_value "$out" reasons)"
  assert_contains "$(out_value "$out" detail)" "patch 없는 변경 파일"
  rm -rf "$in"
}

test_decide_always_exits_zero_and_prints_each_key_once() {
  local in out rc=0
  in=$(new_input)
  rm -rf "$in/workflows" "$in/pr-files.jsonl"
  out=$(sha_decide "$in") || rc=$?
  assert_eq "0" "$rc" "exit code"
  assert_eq "1" "$(printf '%s\n' "$out" | grep -c '^decision=')" "decision once"
  assert_eq "1" "$(printf '%s\n' "$out" | grep -c '^reasons=')" "reasons once"
  rm -rf "$in"
}

# -----------------------------------------------------------------------------
# (타) hold — gh 스텁
# -----------------------------------------------------------------------------
# 스텁 상태 파일: automerge(true|false|fail), comments(기존 코멘트 본문), disable-fail, comment-fail

make_gh_stub() {
  local dir="$1"
  mkdir -p "$dir"
  cat > "$dir/gh" <<'EOF'
#!/usr/bin/env bash
dir="$(cd "$(dirname "$0")" && pwd)"
printf '%s\n' "$*" >> "$dir/calls.log"
case "$1 $2" in
  "pr view")
    case "$*" in
      *autoMergeRequest*)
        st=$(cat "$dir/automerge" 2>/dev/null || echo false)
        [ "$st" = fail ] && exit 1
        echo "$st"
        ;;
      *comments*)
        cat "$dir/comments" 2>/dev/null
        ;;
    esac
    exit 0
    ;;
  "pr merge")
    [ -f "$dir/disable-fail" ] && exit 1
    exit 0
    ;;
  "pr comment")
    [ -f "$dir/comment-fail" ] && exit 1
    n=$(ls "$dir" | grep -c '^comment\.' || true)
    shift 3
    [ "$1" = "--body" ] && printf '%s' "$2" > "$dir/comment.$n"
    exit 0
    ;;
esac
exit 2
EOF
  chmod +x "$dir/gh"
}

run_hold() {
  # run_hold <stub-dir> <reasons> [names] [detail]
  (
    export SELFHOSTED_GH_CMD="$1/gh"
    export PR_URL="https://example.invalid/pr/1"
    export REASONS="$2" NAMES="${3:-}" DETAIL="${4:-}"
    sha_hold
  )
}

count_comments() {
  find "$1" -maxdepth 1 -name 'comment.*' | wc -l | tr -d ' '
}

test_hold_comments_per_reason_with_markers() {
  local tmp
  tmp=$(new_tmp)
  make_gh_stub "$tmp"
  run_hold "$tmp" "selfhosted-action,workflow-file,undetermined" "owner-a/action-a" "patch 없는 변경 파일" >/dev/null 2>&1
  local all
  all=$(cat "$tmp"/comment.* 2>/dev/null)
  assert_contains "$all" "<!-- aaa-selfhosted-review:selfhosted-action -->"
  assert_contains "$all" "NAS self-hosted 러너에서 실행되는 action(\`owner-a/action-a\`)"
  assert_contains "$all" "<!-- aaa-selfhosted-review:workflow-file -->"
  assert_contains "$all" "dependabot-auto-merge.yml"
  assert_contains "$all" "<!-- aaa-selfhosted-review:undetermined -->"
  assert_contains "$all" "사유: patch 없는 변경 파일"
  assert_eq "3" "$(count_comments "$tmp")" "one comment per reason"
  rm -rf "$tmp"
}

test_hold_empty_reasons_means_decision_step_incomplete() {
  local tmp
  tmp=$(new_tmp)
  make_gh_stub "$tmp"
  run_hold "$tmp" "" >/dev/null 2>&1
  local all
  all=$(cat "$tmp"/comment.* 2>/dev/null)
  assert_contains "$all" "<!-- aaa-selfhosted-review:undetermined -->"
  assert_contains "$all" "판정 스텝 미완료"
  rm -rf "$tmp"
}

test_hold_skips_comment_when_marker_exists() {
  local tmp
  tmp=$(new_tmp)
  make_gh_stub "$tmp"
  printf '이전 코멘트\n<!-- aaa-selfhosted-review:selfhosted-action -->\n본문' > "$tmp/comments"
  run_hold "$tmp" "selfhosted-action" "owner-a/action-a" >/dev/null 2>&1
  assert_eq "0" "$(count_comments "$tmp")" "no duplicate comment"
  rm -rf "$tmp"
}

test_hold_disables_enabled_auto_merge() {
  local tmp rc=0
  tmp=$(new_tmp)
  make_gh_stub "$tmp"
  echo true > "$tmp/automerge"
  run_hold "$tmp" "selfhosted-action" "owner-a/action-a" >/dev/null 2>&1 || rc=$?
  assert_eq "0" "$rc" "exit code"
  assert_contains "$(cat "$tmp/calls.log")" "pr merge --disable-auto https://example.invalid/pr/1"
  rm -rf "$tmp"
  # 꺼져 있으면 해제 명령을 부르지 않는다.
  tmp=$(new_tmp)
  make_gh_stub "$tmp"
  echo false > "$tmp/automerge"
  run_hold "$tmp" "selfhosted-action" "owner-a/action-a" >/dev/null 2>&1
  assert_not_contains "$(cat "$tmp/calls.log")" "--disable-auto"
  rm -rf "$tmp"
}

test_hold_fails_when_disable_fails() {
  local tmp rc=0
  tmp=$(new_tmp)
  make_gh_stub "$tmp"
  echo true > "$tmp/automerge"
  : > "$tmp/disable-fail"
  run_hold "$tmp" "selfhosted-action" "owner-a/action-a" >/dev/null 2>&1 || rc=$?
  assert_eq "1" "$rc" "disable failure must surface as non-zero"
  assert_eq "1" "$(count_comments "$tmp")" "the reason comment is still posted"
  rm -rf "$tmp"
  # 상태 조회 자체가 실패하면 해제를 시도하고, 그 해제도 실패하면 non-zero.
  tmp=$(new_tmp)
  make_gh_stub "$tmp"
  echo fail > "$tmp/automerge"
  : > "$tmp/disable-fail"
  rc=0
  run_hold "$tmp" "selfhosted-action" "owner-a/action-a" >/dev/null 2>&1 || rc=$?
  assert_eq "1" "$rc" "unknown state + failed disable must be non-zero"
  rm -rf "$tmp"
}

test_hold_fails_when_comment_fails() {
  local tmp rc=0
  tmp=$(new_tmp)
  make_gh_stub "$tmp"
  : > "$tmp/comment-fail"
  run_hold "$tmp" "workflow-file" >/dev/null 2>&1 || rc=$?
  assert_eq "1" "$rc" "a reason that could not be recorded must be visible"
  rm -rf "$tmp"
}

# -----------------------------------------------------------------------------
# 실제 저장소 — 파생 드라이런·SHA 고정·리터럴 부재·자동 병합 워크플로 구조
# -----------------------------------------------------------------------------

# 비교 기준: 스크립트와 다른 방법(awk)으로 같은 파일에서 "runs-on이 GitHub-hosted 레이블
# 리터럴 또는 그런 리터럴만 든 인라인 목록이 아닌 job"의 uses를 뽑는다.
alt_selfhosted_actions() {
  local f
  for f in "$REPO_ROOT"/.github/workflows/*.yml "$REPO_ROOT"/.github/workflows/*.yaml; do
    [ -f "$f" ] || continue
    awk -v file="$(basename "$f")" '
      /^jobs:/ { in_jobs = 1; next }
      /^[^ #]/ { in_jobs = 0 }
      !in_jobs { next }
      /^  [A-Za-z0-9_-]+:[ \t]*$/ { job = $1; sub(/:$/, "", job); next }
      /^    runs-on:/ { v = $0; sub(/^    runs-on:[ \t]*/, "", v); ro[job] = v; next }
      /^[ \t]*(- )?[ \t]*uses:/ {
        v = $0; sub(/^.*uses:[ \t]*/, "", v); sub(/[ \t].*$/, "", v)
        n++; ujob[n] = job; uval[n] = v
      }
      END { for (i = 1; i <= n; i++) printf "%s\t%s\t%s\n", file, ro[ujob[i]], uval[i] }
    ' "$f"
  done | while IFS=$'\t' read -r file ro val; do
    local hosted=0 item ok
    case "$ro" in
      *'${{'*) hosted=0 ;;
      \[*\])
        ok=1
        for item in $(printf '%s' "${ro#[}" | tr -d ']' | tr ',' ' '); do
          printf '%s' "$item" | grep -Eq '^(ubuntu|windows|macos)-[A-Za-z0-9._-]+$' || ok=0
        done
        hosted=$ok
        ;;
      *) printf '%s' "$ro" | grep -Eq '^(ubuntu|windows|macos)-[A-Za-z0-9._-]+$' && hosted=1 ;;
    esac
    [ "$hosted" -eq 1 ] && continue
    case "$val" in ./*|docker://*|'') continue ;; esac
    printf '%s\t%s\n' "$file" "$(printf '%s' "${val%%@*}" | cut -d/ -f1-2 | tr 'A-Z' 'a-z')"
  done
}

test_dry_run_on_real_workflows_matches_independent_extraction() {
  local script_set alt_set files
  script_set=$(sha_selfhosted_set "$REPO_ROOT/.github/workflows" | sort -u)
  alt_set=$(alt_selfhosted_actions | cut -f2 | sort -u)
  [ -n "$script_set" ] || { fail "script derived an empty set"; return; }
  assert_eq "$alt_set" "$script_set" "derived set must equal independent extraction"
  files=$(alt_selfhosted_actions | cut -f1 | sort -u | tr '\n' ' ')
  local f
  for f in $files; do
    case "$f" in
      deploy.yml|cve-scan.yml) ;;
      *) fail "unexpected workflow with a self-hosted job: $f" ;;
    esac
  done
}

test_every_uses_is_pinned_to_full_sha() {
  local bad
  bad=$(grep -hE '^[[:space:]]*(-[[:space:]]+)?uses:' "$REPO_ROOT"/.github/workflows/*.yml \
    | grep -vE 'uses:[[:space:]]*\./' \
    | grep -vE '@[0-9a-f]{40}([[:space:]]|$)' || true)
  assert_eq "" "$bad" "every uses: must be pinned to a 40-char commit SHA"
}

test_no_literal_action_name_used_to_decide() {
  local name decide_block
  decide_block=$(sha_yaml_to_json "$REPO_ROOT/.github/workflows/dependabot-auto-merge.yml" | jq -r '.jobs.decide | tostring')
  [ -n "$decide_block" ] && [ "$decide_block" != "null" ] || { fail "decide job not found"; return; }
  for name in $(sha_selfhosted_set "$REPO_ROOT/.github/workflows" | sort -u); do
    assert_not_contains "$(cat "$SCRIPT_DIR/selfhosted-actions.sh")" "$name" "script"
    assert_not_contains "$decide_block" "$name" "decide job"
  done
}

automerge_json() {
  sha_yaml_to_json "$REPO_ROOT/.github/workflows/dependabot-auto-merge.yml"
}

test_automerge_workflow_structure() {
  local j
  j=$(automerge_json) || { fail "cannot parse dependabot-auto-merge.yml"; return; }
  assert_eq "0" "$(printf '%s' "$j" | jq '[.jobs.decide.steps[]? | select(has("uses"))] | length')" "decide has no uses step"
  assert_eq "false" "$(printf '%s' "$j" | jq '.jobs.decide | has("container") or has("services")')" "decide has no container/services"
  assert_eq "true" "$(printf '%s' "$j" | jq '[.jobs["auto-merge"].needs] | flatten | index("decide") != null')" "auto-merge needs decide"
  local am_if decide_if hold_if
  am_if=$(printf '%s' "$j" | jq -r '.jobs["auto-merge"].if')
  assert_contains "$am_if" "github.actor == 'dependabot[bot]' && needs.decide.outputs.decision == 'auto-merge'" "auto-merge job if"
  decide_if=$(printf '%s' "$j" | jq -r '.jobs.decide.if')
  assert_contains "$decide_if" "github.actor == 'dependabot[bot]' && github.event.pull_request.head.repo.full_name == github.repository" "decide job if"
  hold_if=$(printf '%s' "$j" | jq -r '.jobs.decide.steps[] | select(.name == "Hold for human review") | .if')
  assert_contains "$hold_if" "!cancelled() && steps.decide.outputs.decision != 'auto-merge'" "hold step if"
  assert_contains "$(printf '%s' "$j" | jq -r '.concurrency.group')" "github.event.pull_request.number" "concurrency group"
  assert_eq "true" "$(printf '%s' "$j" | jq '.concurrency["cancel-in-progress"]')" "cancel-in-progress"
}

# -----------------------------------------------------------------------------
# 실행
# -----------------------------------------------------------------------------
echo "[diag] YAML 파서: $(sha_yaml_parser_name)"

run_test test_selfhosted_only_action_update_is_human_review
run_test test_action_shared_by_selfhosted_and_hosted_is_human_review
run_test test_hosted_only_action_update_is_auto_merge
run_test test_grouped_update_with_one_selfhosted_action_is_human_review
run_test test_compose_image_update_is_auto_merge
run_test test_no_workflow_files_is_undetermined
run_test test_unparsable_workflow_is_undetermined
run_test test_fetch_error_is_undetermined
run_test test_missing_decision_script_reported_by_fetch_is_undetermined
run_test test_missing_pr_file_list_is_undetermined
run_test test_missing_yaml_parser_is_undetermined
run_test test_github_file_without_patch_is_undetermined
run_test test_github_change_without_uses_line_is_undetermined
run_test test_unreadable_uses_value_is_undetermined
run_test test_runs_on_hosted_literal_forms_count_as_hosted
run_test test_runs_on_other_forms_count_as_selfhosted
run_test test_undeterminable_constructs_are_undetermined
run_test test_empty_selfhosted_set_is_undetermined
run_test test_automerge_workflow_change_is_workflow_file
run_test test_names_match_regardless_of_whitespace_quotes_comments_case
run_test test_multiple_reasons_are_all_reported
run_test test_decide_always_exits_zero_and_prints_each_key_once
run_test test_hold_comments_per_reason_with_markers
run_test test_hold_empty_reasons_means_decision_step_incomplete
run_test test_hold_skips_comment_when_marker_exists
run_test test_hold_disables_enabled_auto_merge
run_test test_hold_fails_when_disable_fails
run_test test_hold_fails_when_comment_fails
run_test test_dry_run_on_real_workflows_matches_independent_extraction
run_test test_every_uses_is_pinned_to_full_sha
run_test test_no_literal_action_name_used_to_decide
run_test test_automerge_workflow_structure

echo ""
echo "PASS=$PASS FAIL=$FAIL"
if [ "$FAIL" -ne 0 ]; then
  exit 1
fi
exit 0
