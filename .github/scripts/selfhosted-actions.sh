#!/usr/bin/env bash
# =============================================================================
# Dependabot PR 자동 병합 판정 — NAS self-hosted job이 쓰는 action 갱신은 사람 검토
# SPEC-INFRA-CVE-SCAN-005 REQ-CVE-017 (plan.md § 자동 병합 판정)
# =============================================================================
# dependabot-auto-merge.yml의 decide job이 base 브랜치에서 이 파일을 받아 실행한다.
#
#   decide <input-dir>   판정. 입력은 파일뿐이다(네트워크 호출 없음). 항상 0으로 끝나며
#                        마지막에 decision=/reasons=/names=/detail= 네 줄을 한 번에 출력한다.
#   hold                 사람 검토 처리: 켜진 auto-merge 해제 시도 + 사유 코멘트.
#                        해제·코멘트가 실패하면 non-zero(PR의 실패 체크로 드러난다).
#   selfhosted-set <dir> 워크플로 디렉토리에서 파생한 self-hosted action 집합(드라이런).
#
# <input-dir> 구성(Fetch 스텝이 만든다):
#   workflows/*.yml|*.yaml  판정 시점 base 브랜치 HEAD의 워크플로 파일
#   pr-files.jsonl          PR 변경 파일 목록, 한 줄에 {"filename":…,"patch":…}
#   fetch-error             (있으면) 입력 수집 실패 사유, 한 줄에 하나
#
# 판정에 쓰는 action 이름은 이 파일에 적지 않는다 — 전부 base 워크플로에서 파생한다.
# 리터럴로 비교하는 것은 판정 장치 자신의 위치(자동 병합 워크플로 경로) 하나뿐이다.
#
# 외부 명령 교체(테스트): SELFHOSTED_GH_CMD(기본 gh), SELFHOSTED_YAML_PARSER(YAML→JSON 필터 명령).

: "${SELFHOSTED_GH_CMD:=gh}"

SHA_AUTOMERGE_WORKFLOW='.github/workflows/dependabot-auto-merge.yml'
SHA_COMMENT_MARKER_PREFIX='aaa-selfhosted-review'

# -----------------------------------------------------------------------------
# YAML → JSON
# -----------------------------------------------------------------------------
# 러너 이미지 기본 도구 중 쓸 수 있는 것을 고른다: yq(mikefarah v4) → python3+PyYAML → ruby(Psych).
# decide job은 action을 실행하지 않으므로 도구를 설치하지 않는다. 하나도 없으면 127.

sha_yaml_parser_name() {
  if [ -n "${SELFHOSTED_YAML_PARSER:-}" ]; then
    printf 'override:%s\n' "$SELFHOSTED_YAML_PARSER"
  elif command -v yq >/dev/null 2>&1 && yq --version 2>&1 | grep -q 'mikefarah'; then
    printf 'yq\n'
  elif command -v python3 >/dev/null 2>&1 && python3 -c 'import yaml' >/dev/null 2>&1; then
    printf 'python3-yaml\n'
  elif command -v ruby >/dev/null 2>&1 && ruby -ryaml -rjson -e '' >/dev/null 2>&1; then
    printf 'ruby\n'
  else
    printf 'none\n'
  fi
}

# sha_yaml_to_json <file>  → stdout JSON. 파서 없음 127, 해석 실패 그 밖의 non-zero.
sha_yaml_to_json() {
  local f="$1"
  case "$(sha_yaml_parser_name)" in
    override:*)
      command -v "$SELFHOSTED_YAML_PARSER" >/dev/null 2>&1 || return 127
      "$SELFHOSTED_YAML_PARSER" < "$f"
      ;;
    yq) yq -o=json '.' "$f" ;;
    python3-yaml)
      python3 -c 'import sys, json, yaml; json.dump(yaml.safe_load(sys.stdin), sys.stdout, default=str)' < "$f"
      ;;
    ruby)
      ruby -ryaml -rjson -e 'puts JSON.generate(YAML.safe_load(STDIN.read, aliases: true))' < "$f"
      ;;
    *) return 127 ;;
  esac
}

# -----------------------------------------------------------------------------
# self-hosted action 집합 S (base 워크플로, plan.md 판정 규칙 3 / D16)
# -----------------------------------------------------------------------------
# job은 runs-on이 GitHub-hosted 레이블 리터럴(ubuntu-/windows-/macos-, 식 아님)이거나 그런
# 리터럴만 든 목록일 때만 hosted다. 그 밖의 모든 형태(self-hosted, 레이블만 적은 목록, 섞인 목록,
# 식, 객체, runs-on 없음)는 self-hosted로 간주한다. 실행 위치나 action 집합을 파일만으로 알 수 없는
# 구성은 판정 불가(X)로 낸다.
# 출력: "S<TAB>owner/repo"(소문자) 또는 "X<TAB>세부 사유".

# jq 프로그램이다 — $j 등은 셸이 아니라 jq 변수다.
SHA_JOBS_JQ='
def hosted_label: type == "string" and (test("\\$\\{\\{") | not) and test("^(ubuntu|windows|macos)-[A-Za-z0-9._-]+$");
def is_hosted: hosted_label or (type == "array" and length > 0 and all(.[]; hosted_label));
def action_name:
  split("@")[0] | split("/")
  | if length >= 2 and (.[0] | length) > 0 and (.[1] | length) > 0
    then (.[0] + "/" + .[1]) | ascii_downcase
    else null end;
(.jobs // {}) as $jobs
| if ($jobs | type) != "object" then "X\t워크플로 파일 해석 실패"
  else
    $jobs | to_entries[] | .value as $j
    | if ($j | type) != "object" then "X\t워크플로 파일 해석 실패"
      elif ($j | has("uses")) then "X\t재사용 워크플로 호출"
      elif ($j["runs-on"] | is_hosted) then empty
      else
        (if ($j | has("container")) then "X\tself-hosted job의 container" else empty end),
        (if ($j | has("services")) then "X\tself-hosted job의 services" else empty end),
        (($j.steps // []) as $steps
          | if ($steps | type) != "array" then "X\t워크플로 파일 해석 실패"
            else
              $steps[] | select(type == "object" and has("uses")) | .uses
              | if type != "string" then "X\t워크플로 파일 해석 실패"
                elif startswith("./") or startswith("../") then "X\tself-hosted job의 로컬 action"
                elif startswith("docker://") then "X\tself-hosted job의 docker 스텝"
                else (action_name | if . == null then "X\t워크플로 파일 해석 실패" else "S\t" + . end)
                end
            end)
      end
  end
'

sha_derive_selfhosted() {
  local dir="$1" f n=0 json rc
  for f in "$dir"/*.yml "$dir"/*.yaml; do
    [ -f "$f" ] || continue
    n=$((n + 1))
    rc=0
    json=$(sha_yaml_to_json "$f" 2>/dev/null) || rc=$?
    if [ "$rc" -eq 127 ]; then
      printf 'X\tYAML 파서 없음\n'
      continue
    fi
    if [ "$rc" -ne 0 ] || [ -z "$json" ]; then
      printf 'X\t워크플로 파일 해석 실패\n'
      continue
    fi
    printf '%s' "$json" | jq -r "$SHA_JOBS_JQ" 2>/dev/null || printf 'X\t워크플로 파일 해석 실패\n'
  done
  [ "$n" -gt 0 ] || printf 'X\t워크플로 파일 없음\n'
}

# sha_selfhosted_set <workflows-dir>  (드라이런) — S만 한 줄에 하나. 판정 불가 구성이 있으면 non-zero.
sha_selfhosted_set() {
  local out
  out=$(sha_derive_selfhosted "$1")
  printf '%s\n' "$out" | awk -F'\t' '$1 == "S" { print $2 }' | sort -u
  ! printf '%s\n' "$out" | grep -q '^X'
}

# -----------------------------------------------------------------------------
# 갱신 대상 action 집합 U (PR diff, plan.md 판정 규칙 4 / D15)
# -----------------------------------------------------------------------------

# sha_action_from_uses_value <uses: 뒤의 원문>  → owner/repo(소문자). 읽히지 않으면 1.
sha_action_from_uses_value() {
  local v="$1" re='^([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)(/[^@]*)?(@.*)?$'
  v=$(printf '%s' "$v" | sed -E 's/[[:space:]]+#.*$//; s/^[[:space:]]+//; s/[[:space:]]+$//')
  case "$v" in
    \"*\") v=${v#\"}; v=${v%\"} ;;
    \'*\') v=${v#\'}; v=${v%\'} ;;
  esac
  v=$(printf '%s' "$v" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')
  case "$v" in
    ''|./*|../*|docker://*) return 1 ;;
  esac
  [[ "$v" =~ $re ]] || return 1
  printf '%s/%s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" | tr '[:upper:]' '[:lower:]'
}

# sha_derive_updates <pr-files.jsonl>
#   출력: "U<TAB>owner/repo" / "W<TAB>-"(자동 병합 워크플로 수정) / "X<TAB>세부 사유"
sha_derive_updates() {
  local files="$1" stream kind a b cur="" cur_patch=0 found=0 v name
  local re='^[[:space:]]*(-[[:space:]]+)?uses:[[:space:]]*(.*)$'
  if [ ! -s "$files" ]; then
    printf 'X\tPR 파일 목록 없음\n'
    return 0
  fi
  if ! stream=$(jq -r '
      "F\t" + (.filename // "") + "\t" + (if ((.patch // "") | length) > 0 then "1" else "0" end),
      ((.patch // "") | split("\n")[] | select(test("^[+-]")) | "L\t" + .)
    ' "$files" 2>/dev/null); then
    printf 'X\tPR 파일 목록 해석 실패\n'
    return 0
  fi
  # 파일 하나가 끝날 때: .github 아래 patch가 있는데 uses 변경 줄을 못 찾았으면 판정 불가
  finish_file() {
    case "$cur" in
      .github/*) [ "$cur_patch" = 1 ] && [ "$found" = 0 ] && printf 'X\tuses 변경 없는 .github 변경\n' ;;
    esac
    return 0
  }
  while IFS= read -r line; do
    kind=${line%%$'\t'*}
    case "$kind" in
      F)
        finish_file
        a=${line#F$'\t'}
        cur=${a%$'\t'*}
        cur_patch=${a##*$'\t'}
        found=0
        if [ -z "$cur" ]; then
          printf 'X\tPR 파일 목록 해석 실패\n'
          continue
        fi
        [ "$cur" = "$SHA_AUTOMERGE_WORKFLOW" ] && printf 'W\t-\n'
        case "$cur" in
          .github/*) [ "$cur_patch" = 1 ] || printf 'X\tpatch 없는 변경 파일\n' ;;
        esac
        ;;
      L)
        case "$cur" in .github/*) ;; *) continue ;; esac
        b=${line#L$'\t'}
        b=${b:1}
        if [[ "$b" =~ $re ]]; then
          found=1
          v=${BASH_REMATCH[2]}
          if name=$(sha_action_from_uses_value "$v"); then
            printf 'U\t%s\n' "$name"
          else
            printf 'X\towner/repo로 읽히지 않는 uses 값\n'
          fi
        fi
        ;;
    esac
  done <<< "$stream"
  finish_file
}

# -----------------------------------------------------------------------------
# 판정 (plan.md 판정 규칙 1~6)
# -----------------------------------------------------------------------------

sha_emit_decision() {
  printf 'decision=%s\nreasons=%s\nnames=%s\ndetail=%s\n' "$1" "$2" "$3" "$4"
}

sha_decide() {
  local in="$1" s_out u_out details s_set u_set inter reasons=""
  if ! command -v jq >/dev/null 2>&1; then
    sha_emit_decision human-review undetermined "" "jq 없음"
    return 0
  fi
  s_out=$(sha_derive_selfhosted "$in/workflows")
  u_out=$(sha_derive_updates "$in/pr-files.jsonl")
  s_set=$(printf '%s\n' "$s_out" | awk -F'\t' '$1 == "S" { print $2 }' | sort -u)
  u_set=$(printf '%s\n' "$u_out" | awk -F'\t' '$1 == "U" { print $2 }' | sort -u)

  details=$(
    {
      [ -f "$in/fetch-error" ] && grep -v '^[[:space:]]*$' "$in/fetch-error"
      printf '%s\n%s\n' "$s_out" "$u_out" | awk -F'\t' '$1 == "X" { print $2 }'
      if [ -z "$s_set" ] && ! printf '%s\n' "$s_out" | grep -q '^X'; then
        printf 'self-hosted job 없음\n'
      fi
    } | awk 'NF && !seen[$0]++'
  )

  inter=""
  if [ -n "$s_set" ] && [ -n "$u_set" ]; then
    inter=$(printf '%s\n' "$u_set" | grep -Fxf <(printf '%s\n' "$s_set") || true)
  fi

  [ -n "$inter" ] && reasons="selfhosted-action"
  if printf '%s\n' "$u_out" | grep -q '^W'; then
    reasons="${reasons:+$reasons,}workflow-file"
  fi
  [ -n "$details" ] && reasons="${reasons:+$reasons,}undetermined"

  if [ -z "$reasons" ]; then
    sha_emit_decision auto-merge "" "" ""
  else
    sha_emit_decision human-review "$reasons" \
      "$(printf '%s' "$inter" | paste -sd, -)" \
      "$(printf '%s' "$details" | awk 'NF' | paste -sd, - | sed 's/,/, /g')"
  fi
  return 0
}

# -----------------------------------------------------------------------------
# 사람 검토 처리 (Hold 스텝, plan.md § 사람 검토로 보낼 때)
# -----------------------------------------------------------------------------
# 입력 환경변수: PR_URL, REASONS(쉼표), NAMES(쉼표), DETAIL

sha_comment_body() {
  local code="$1" names="$2" detail="$3" marker
  marker="<!-- ${SHA_COMMENT_MARKER_PREFIX}:${code} -->"
  case "$code" in
    selfhosted-action)
      printf '%s\n이 PR은 NAS self-hosted 러너에서 실행되는 action(`%s`)을 갱신하므로 자동 병합하지 않았습니다. 새 커밋의 변경 내용을 검토한 뒤 직접 병합하세요.' \
        "$marker" "$(printf '%s' "$names" | sed 's/,/`, `/g')"
      ;;
    workflow-file)
      printf '%s\n이 PR은 자동 병합 판정 워크플로(`dependabot-auto-merge.yml`) 자체를 바꾸므로 자동 병합하지 않았습니다. 이 파일의 action은 App 비밀 키와 함께 실행되므로 변경 내용을 검토한 뒤 직접 병합하세요.' \
        "$marker"
      ;;
    *)
      printf '%s\n자동 병합해도 되는지 판정하지 못해(사유: %s) 자동 병합을 걸지 않았습니다. 판정 실패 원인을 확인한 뒤 직접 병합하거나 워크플로를 다시 실행하세요.' \
        "$marker" "${detail:-알 수 없음}"
      ;;
  esac
}

sha_hold() {
  local reasons="${REASONS:-}" names="${NAMES:-}" detail="${DETAIL:-}" pr="${PR_URL:-}"
  local rc=0 am existing code
  if [ -z "$reasons" ]; then
    reasons=undetermined
    detail="판정 스텝 미완료"
  fi

  # 1) 이미 켜진 auto-merge 해제 시도 — 상태를 못 읽으면 해제를 시도한다(fail-visible).
  am=$("$SELFHOSTED_GH_CMD" pr view "$pr" --json autoMergeRequest --jq '.autoMergeRequest != null' 2>/dev/null) || am=unknown
  if [ "$am" != "false" ]; then
    if ! "$SELFHOSTED_GH_CMD" pr merge --disable-auto "$pr"; then
      echo "::error::auto-merge 해제 실패(상태: ${am}) — 운영자가 직접 해제해야 합니다(plan.md V7)"
      rc=1
    fi
  fi

  # 2) 사유별 코멘트 — 같은 마커가 이미 있으면 다시 달지 않는다.
  existing=$("$SELFHOSTED_GH_CMD" pr view "$pr" --json comments --jq '.comments[].body' 2>/dev/null) || existing=""
  for code in $(printf '%s' "$reasons" | tr ',' ' '); do
    case "$existing" in
      *"<!-- ${SHA_COMMENT_MARKER_PREFIX}:${code} -->"*) continue ;;
    esac
    if ! "$SELFHOSTED_GH_CMD" pr comment "$pr" --body "$(sha_comment_body "$code" "$names" "$detail")"; then
      echo "::error::사람 검토 사유 코멘트 작성 실패(${code})"
      rc=1
    fi
  done
  return "$rc"
}

# -----------------------------------------------------------------------------
# 명령 진입점
# -----------------------------------------------------------------------------

sha_main() {
  local cmd="${1:-}"
  [ $# -gt 0 ] && shift
  case "$cmd" in
    decide) sha_decide "$@" ;;
    hold) sha_hold ;;
    selfhosted-set) sha_selfhosted_set "$@" ;;
    *)
      echo "usage: selfhosted-actions.sh {decide <input-dir>|hold|selfhosted-set <workflows-dir>}" >&2
      return 2
      ;;
  esac
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  set -u
  sha_main "$@"
fi
