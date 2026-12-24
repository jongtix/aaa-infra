# KRX 국내 일봉 07:00 전환 런북

> 근거: SPEC-COLLECTOR-AFTERMKT-002 REQ-AM2-011·013·016·017·018, plan.md M6, [ADR-037](../ADR/ADR-037-krx-daily-next-open-day-0700.md)
>
> 국내 일봉 체인(일봉 → 투자자 매매동향 → 공매도)을 21:00에서 **다음 개장일 07:00**으로 옮기는 배포와, 21:00 체계에서 굳은 가격을 바로잡는 수동 정정 절차입니다. **DB 쓰기는 6절의 root 수동 SQL 하나뿐이며, 실행마다 사용자 승인을 받습니다.** 도구 기반 재수집, DELETE, 가격 외 컬럼 정정은 하지 않습니다.

## 1. 선행조건

모두 확인되기 전에는 배포하지 않습니다.

- 확정 게이트 통과(REQ-AM2-015): `.moai/reports/aftermkt-002/gate/`에 실행일 유형별 `max(복귀 틱) + 15분 ≤ 07:00` 판정이 있고 모두 참입니다. 거짓인 유형이 있으면 OQ-1 사용자 결정이 기록돼 있어야 합니다. 휴장일 다음 실행일(2026-12-28, 2027-01-04)은 측정하지 않았다면 월요일 판정을 따릅니다.
- 캘린더 전제 점검(plan.md §6 1a): KRX 캘린더의 최근 30일 + 향후 20일에 빠진 날짜가 0이고 토·일이 모두 휴장입니다. 빠진 날이 있으면 C(t) 계산 불가로 국내 쓰기가 멈춥니다(REQ-AM2-006).
- collector 릴리스에 C(t)·체인 07:00·저장 가드·백필 캡 세 `fix` 커밋과 불일치 카운터 `feat` 커밋이 **함께** 들어 있습니다. 일부만 나가면 그 사이 02:00 백필이 복귀 전 값을 굳힙니다(plan.md R7).
- aaa-infra 커밋 두 개가 준비돼 있고 아직 push하지 않았습니다.
  - (가) B-1·B-4·B-5 재배선 + D-1 문구 + 건너뜀 카운터 룰 `CollectorDomesticConfirmedDateSkipped` — 배포일에 push
  - (나) 불일치 알림 룰 `CollectorDailyOhlcvMismatchDetected` — **5절 정정 검증 뒤에만** push(P-2)

## 2. 배포일 X 고르기

X는 KRX 개장일이어야 합니다. 시각 제한은 두 가지입니다.

| 단계 | 끝나야 하는 시각 | 어기면 |
|------|------------------|--------|
| collector 배포 완료 | X 20:55 이전 | 구 21:00 체인이 X를 미확정 값으로 저장합니다. 정정 범위가 [2026-12-11, X]로 늘어납니다 |
| aaa-infra (가) 반영 | collector 배포 뒤, X 21:30 이전 | 21:30에 구 B-1이 공유 게이지(21:00에 X로 전환)와 워터마크(X−1)를 비교해 PAGE 오탐을 냅니다 |

순서를 거꾸로 하면 안 됩니다. 룰을 먼저 반영하면 새 시리즈가 아직 없어 B-1이 빈 결과가 되고, 그 사이 실제 장애도 울리지 않습니다.

20:55를 넘길 것 같으면 그날 배포하지 않고 다음 개장일로 미룹니다. 이미 넘겨 배포했다면 5절 정정 범위의 끝을 "21:00 체인으로 수집된 마지막 거래일"로 다시 정하고, DB `created_at`으로 그 날짜를 확인합니다.

## 3. 배포

### 3.1 collector

collector `main`에 push하면 Release → Docker → Deploy 순서로 진행됩니다. 진행은 `gh run watch`로 봅니다.

```bash
gh run list --repo jongtix/aaa-collector --limit 5
gh run watch <run-id> --repo jongtix/aaa-collector --exit-status
```

Deploy가 끝난 시각(KST)을 **배포 완료 시각**으로 기록합니다. 그다음 새 시리즈가 나오는지 확인합니다. VictoriaMetrics는 호스트에 포트를 열지 않으므로 컨테이너 안에서 조회합니다(`scripts/backup-mysql.sh`와 같은 방식).

```bash
ssh nas-ugreen "docker exec aaa-victoriametrics wget -qO- --post-data 'query=aaa_collector_expected_watermark_daily_seconds' http://127.0.0.1:8428/api/v1/query"
ssh nas-ugreen "docker exec aaa-victoriametrics wget -qO- --post-data 'query=aaa_collector_domestic_confirmed_date_skip_total' http://127.0.0.1:8428/api/v1/query"
ssh nas-ugreen "docker exec aaa-victoriametrics wget -qO- --post-data 'query=aaa_collector_daily_ohlcv_mismatch_total' http://127.0.0.1:8428/api/v1/query"
```

- 첫 번째 결과에 `market="domestic"`과 `market="overseas"` 두 시리즈가 있고, 국내 값은 X−1의 KST 자정 epoch입니다(X 07:00이 지났으므로 C = X−1).
- 두 번째·세 번째 결과에 `path="chain"`·`path="backfill"` 시리즈가 각각 값 0으로 있습니다.

국내 시리즈가 없으면 C(t)를 계산하지 못하는 상태입니다. (가)를 반영하지 않고 원인부터 확인합니다(캘린더 누락, collector 로그의 건너뜀 WARN).

### 3.2 aaa-infra (가)

(가) 커밋을 push하면 CD가 `config/vmalert/rules.yml`을 NAS에 동기화합니다. 반영 시각을 기록하고, vmalert가 새 룰을 읽었는지 확인합니다.

```bash
gh run list --repo jongtix/aaa-infra --limit 5
gh run watch <run-id> --repo jongtix/aaa-infra --exit-status
ssh nas-ugreen "docker exec aaa-vmalert wget -qO- http://127.0.0.1:8880/api/v1/rules" \
  | jq -r '.data.groups[] | select(.name == "collector-watermark-freshness-immediate" or .name == "collector-domestic-confirmed-date") | .rules[] | "\(.name)\t\(.query)"' \
  | grep -E 'StaleDomesticDaily|StaleInvestorTrend|StaleShortSaleDomestic|ConfirmedDateSkipped'
```

B-1·B-4·B-5의 식에 `aaa_collector_expected_watermark_daily_seconds`가 있고 `CollectorDomesticConfirmedDateSkipped`가 보여야 합니다. 이 확인까지 X 21:30 전에 끝냅니다.

> vmalert 컨테이너 안에 `wget`이 있는지, CD가 vmalert를 다시 읽히는지는 이 런북 작성 시점에 확인하지 않았습니다. 첫 실행에서 결과를 이 절에 적어 둡니다.

## 4. 배포일 확인 (AC-AM2-016)

| 확인 | 방법 | 기대 |
|------|------|------|
| 배포 창 | 3절 기록 | collector 완료 < X 20:55 < (가) 반영 < X 21:30 |
| 구 21:00 체인 없음 | collector 로그(VictoriaLogs), X 20:55~21:30 | 국내 일봉 체인 시작 로그 0건 |
| 기대 실행 알림 없음 | 아래 쿼리, X+1 07:00 기준 31시간 창 | 결과 없음 |
| 첫 07:00 수집 | 아래 SQL | 거래일 X 행의 `MIN(created_at)` ≥ X+1 07:00 |
| 07:30 B-1 무발화 | 텔레그램·아래 쿼리를 B-1 이름으로 | 발화 없음 |

```bash
# X+1 07:00 KST의 epoch를 time 인자로 넣는다(예: date -d 'YYYY-MM-DD 07:00 KST' +%s)
ssh nas-ugreen "docker exec aaa-victoriametrics wget -qO- --post-data 'time=여기에_epoch&query=max_over_time(ALERTS{alertname=\"CollectorBatchStaleExpectedRun\",alertstate=\"firing\",batch=~\"domestic-supply-(investor|short-sale)\"}[31h])' http://127.0.0.1:8428/api/v1/query"
```

발화가 있으면 배포 재시작 때 캐치업이 체인을 다시 돌렸는지부터 봅니다. 캐치업 재실행은 0행이어도 완료 스탬프를 찍어 이 알림을 막습니다(spec.md §2.5 D).

첫 07:00 수집 확인 SQL은 SELECT 권한 계정으로 실행합니다. 계정·cnf 준비는 [RUNBOOK-krx-aftermkt-final-diff.md](RUNBOOK-krx-aftermkt-final-diff.md) 4절을 그대로 따릅니다.

```sql
SELECT MIN(o.created_at), MAX(o.created_at), COUNT(*)
FROM daily_ohlcv o JOIN stocks s ON s.id = o.stock_id
WHERE s.market IN ('KOSPI','KOSDAQ','KRX') AND s.asset_type IN ('STOCK','ETF','ETN','COMMODITY')
  AND o.trade_date = '여기에_X';
```

## 5. 전환 진단 (REQ-AM2-017)

정정 범위는 [2026-12-11, X−1]이고 대상은 `daily_ohlcv`의 가격 4컬럼(시가·고가·저가·종가)뿐입니다.

### 5.1 기준값을 얻는 방법

지난 거래일에는 같은 날 15:35~16:00 스냅샷이 없습니다. 그래서 거래일 D의 **두 번째 다음 개장일 07:00 이후**에 KIS를 두 번, 서로 다른 개장일에 읽고, 두 값이 같을 때만 그 값을 기준으로 씁니다. 다르면 "기준 불확정"으로 보고하고 정정하지 않습니다.

범위의 마지막 날 X−1의 두 번째 다음 개장일은 X+1입니다. 따라서:

- **1차 조회**: X+1 이후 개장일
- **2차 조회**: 1차보다 개장일로 하루 이상 뒤

두 조회 모두 09:00 이후, collector 배치 시각(07:00 체인, 19:00 신용잔고, 20:00 SSVC 정정) 근처를 피해 실행합니다. 진단 스크립트가 collector와 같은 KIS 키를 쓰기 때문입니다.

### 5.2 진단 실행 — 기존 스크립트 그대로

조회는 [RUNBOOK-krx-aftermkt-final-diff.md](RUNBOOK-krx-aftermkt-final-diff.md)의 `domestic-final-diff.sh`를 **수정 없이** 씁니다. 그 런북의 3절(추출·해시), 4절(환경 준비), 5절(실행)을 따르고, 경계는 `-b X−1`, 출력은 실행마다 다른 디렉터리로 둡니다.

```bash
bash domestic-final-diff.sh -b "여기에_X-1" -c "여기에_40자_커밋" -o "$HOME/aftermkt2/read1"   # 1차 조회일
bash domestic-final-diff.sh -b "여기에_X-1" -c "여기에_40자_커밋" -o "$HOME/aftermkt2/read2"   # 2차 조회일
```

그 스크립트는 [2026-08-03, 2026-08-06] ∪ [2026-09-14, B] 전체를 비교하고 세 테이블의 초안을 만듭니다. **이 전환에서는 그 초안(`update-draft.sql`)을 쓰지 않습니다.** 필요한 것은 두 실행의 `kis_daily.tsv`·`db_daily.tsv`·`stocks.tsv`·`pairs.tsv`·`report.md`이며, 아래 5.3이 이것을 합칩니다. 종료 코드 2(실행 오류)인 실행은 쓰지 않습니다.

### 5.3 가격 정정 초안 — `price-draft.sh`

DB·KIS를 호출하지 않는 오프라인 단계입니다. 두 진단 결과를 합쳐 다음을 만듭니다.

| 파일 | 내용 |
|------|------|
| `price-update-draft.sql` | 가격 4컬럼 CAS UPDATE 초안. 자동 실행 금지 |
| `price-pairs.tsv` | (종목, 거래일)마다 일치·가격 불일치·기준 불확정·제외 |
| `uncertain.tsv` | 두 조회의 가격이 달라 기준을 못 정한 쌍 |
| `report.md` | 분류 합계, 두 조회 시각, 가격 외 차이 건수(보고만) |

판정 규칙:

- 두 조회 중 하나라도 행이 없거나 가격이 숫자가 아니거나 0 이하 → **제외**
- 가격 4컬럼 중 하나라도 두 조회가 다름 → **기준 불확정**(초안에 넣지 않음)
- 두 조회가 같고 DB와 다른 가격 컬럼이 있음 → **가격 불일치**, 그 컬럼만 SET
- 거래량·거래대금, `investor_trend`·`short_sale_domestic`의 차이는 건수로만 보고합니다(OQ-3)

추출과 실행:

```bash
git -C aaa-infra show "$COMMIT:docs/runbooks/RUNBOOK-krx-daily-0700-transition.md" \
  | awk '/^```bash price-draft\.sh$/{f=1;next} f&&/^```$/{exit} f' > price-draft.sh
shasum -a 256 price-draft.sh
bash price-draft.sh -1 "$HOME/aftermkt2/read1/run-여기에_시각" -2 "$HOME/aftermkt2/read2/run-여기에_시각" \
  -f 2026-12-11 -t "여기에_X-1" -o "$HOME/aftermkt2/draft"
echo "exit=$?"
```

종료 코드: 0 = 정정 대상 0, 1 = 정정 대상 있음, 2 = 실행 오류(파일 없음, 두 조회가 같은 날, 경계 B가 구간 끝보다 이름 등). 2는 "정정 대상 0"으로 읽지 않습니다.

`report.md`의 가격 기준 불확정이 0이 아니면 그 쌍은 사용자 결정에 올립니다. 결정이 기록되기 전에는 그 쌍을 COMMIT 대상에 넣지 않습니다(AC-AM2-017).

```bash price-draft.sh
#!/usr/bin/env bash
# price-draft.sh — SPEC-COLLECTOR-AFTERMKT-002 REQ-AM2-016(b)·017 전환 정정 초안
# domestic-final-diff.sh 실행 결과 두 개(서로 다른 개장일)를 합쳐 daily_ohlcv 가격 4컬럼의
# CAS UPDATE 초안만 만든다. DB·KIS를 호출하지 않는 오프라인 단계다.
# 종료 코드: 0=가격 정정 대상 0, 1=정정 대상 있음, 2=실행 오류.
set -euo pipefail
export LC_ALL=C
umask 077

die() { echo "ERROR: $*" >&2; exit 2; }

RUN1="" RUN2="" FROM="" TO="" OUT=""
while getopts ':1:2:f:t:o:' opt; do
  case "$opt" in
    1) RUN1="$OPTARG" ;;
    2) RUN2="$OPTARG" ;;
    f) FROM="$OPTARG" ;;
    t) TO="$OPTARG" ;;
    o) OUT="$OPTARG" ;;
    *) die "알 수 없는 옵션이거나 값이 없음: -$OPTARG" ;;
  esac
done
shift $((OPTIND - 1))
[ $# -eq 0 ] || die "해석할 수 없는 인자: $*"
for v in RUN1 RUN2 FROM TO OUT; do [ -n "${!v}" ] || die "$v 누락"; done
for d in "$FROM" "$TO"; do [[ $d =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || die "날짜 형식 오류(YYYY-MM-DD): $d"; done
[[ ! $TO < $FROM ]] || die "구간 끝($TO)이 시작($FROM)보다 이름"
for r in "$RUN1" "$RUN2"; do
  for f in report.md stocks.tsv kis_daily.tsv db_daily.tsv pairs.tsv; do
    [ -f "$r/$f" ] || die "진단 산출물 없음: $r/$f"
  done
done

field() { # $1=report.md $2=머리말 이름 → 값
  awk -v k="- $2: " 'index($0, k) == 1 { print substr($0, length(k) + 1); exit }' "$1"
}
AT1="$(field "$RUN1/report.md" "실행 시각")"
AT2="$(field "$RUN2/report.md" "실행 시각")"
B1="$(field "$RUN1/report.md" "경계 B")"
B2="$(field "$RUN2/report.md" "경계 B")"
for v in AT1 AT2 B1 B2; do [ -n "${!v}" ] || die "report.md 머리말에서 $v를 읽지 못함"; done
[[ ${AT1:0:10} < ${AT2:0:10} ]] || die "두 조회가 서로 다른 날이 아니거나 순서가 바뀜: $AT1 / $AT2"
[[ ! $B1 < $TO && ! $B2 < $TO ]] || die "진단 경계 B($B1, $B2)가 구간 끝 $TO보다 이름"

mkdir -p "$OUT"
FINAL="$OUT/price-$(TZ=Asia/Seoul date +%Y%m%d-%H%M%S)"
[ ! -e "$FINAL" ] || die "출력 경로가 이미 있음: $FINAL"
WORK="$(mktemp -d "$OUT/.work.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

awk -v FROM="$FROM" -v TO="$TO" -v WORK="$WORK" '
BEGIN {
  FS = "\t"; OFS = "\t"
  split("open_price high_price low_price close_price volume trading_value", C, " ")
  print "stock_id", "symbol", "trade_date", "class", "changed", "detail" > (WORK "/price-pairs.tsv")
}
function isnum(v) { return v ~ /^-?[0-9]+(\.[0-9]+)?$/ }
function norm(v) {
  v = v ""
  if (v ~ /^-?[0-9]+\.[0-9]+$/) { sub(/0+$/, "", v); sub(/\.$/, "", v) }
  if (v == "-0") v = "0"
  return v
}
function inrange(d) { return !(d < FROM) && !(d > TO) }
function out(cls, cols, detail) { print sid, SYM[sid], date, cls, cols, detail > (WORK "/price-pairs.tsv") }
src == "stocks" { SYM[$1] = $2; next }
src == "k1" { if (inrange($2)) { k = $1 SUBSEP $2; h1[k] = 1; for (i = 1; i <= 6; i++) k1[k, i] = $(i + 2) } next }
src == "k2" { if (inrange($2)) { k = $1 SUBSEP $2; h2[k] = 1; for (i = 1; i <= 6; i++) k2[k, i] = $(i + 2) } next }
src == "db" {
  if (($1 in SYM) && inrange($2)) { k = $1 SUBSEP $2; key[++n] = k; for (i = 1; i <= 6; i++) db[k, i] = $(i + 2) }
  next
}
src == "pairs" {
  if (FNR > 1 && inrange($4) && ($5 == "investor_trend" || $5 == "short_sale_domestic") && $6 == "불일치") other[$5]++
  next
}
END {
  for (j = 1; j <= n; j++) {
    k = key[j]; split(k, p, SUBSEP); sid = p[1]; date = p[2]
    if (!(k in h1) || !(k in h2)) { out("제외", "", "KIS 행 없음(1차 또는 2차)"); continue }
    bad = 0
    for (i = 1; i <= 4; i++) if (!isnum(k1[k, i]) || !isnum(k2[k, i]) || k1[k, i] + 0 <= 0 || k2[k, i] + 0 <= 0) bad = 1
    if (bad) { out("제외", "", "KIS 가격 검증 실패"); continue }
    diff = ""
    for (i = 1; i <= 4; i++) if (norm(k1[k, i]) != norm(k2[k, i])) diff = diff (diff == "" ? "" : ",") C[i] "(" norm(k1[k, i]) "/" norm(k2[k, i]) ")"
    if (diff != "") { out("기준 불확정", "", diff); uncertain++; continue }
    st = ""; wh = ""; cols = ""
    for (i = 1; i <= 4; i++) if (norm(db[k, i]) != norm(k1[k, i])) {
      st = st C[i] " = " norm(k1[k, i]) ", "
      wh = wh " AND " C[i] (db[k, i] == "NULL" ? " IS NULL" : " = " db[k, i])
      cols = cols (cols == "" ? "" : ",") C[i]
    }
    note = ""
    for (i = 5; i <= 6; i++) {
      if (!isnum(k1[k, i]) || !isnum(k2[k, i])) continue
      if (norm(k1[k, i]) != norm(k2[k, i])) { nonprice_uncertain[C[i]]++; continue }
      if (norm(db[k, i]) != norm(k1[k, i])) { nonprice_diff[C[i]]++; note = note (note == "" ? "" : ",") C[i] }
    }
    if (st != "") {
      print "UPDATE daily_ohlcv SET " st "updated_at = NOW() WHERE stock_id = " sid " AND trade_date = '\''" date "'\''" wh ";" > (WORK "/draft.body")
      out("가격 불일치", cols, note == "" ? "" : "가격 외 차이(보고만): " note); drafts++
    } else out("일치", "", note == "" ? "" : "가격 외 차이(보고만): " note)
  }
  printf "pairs=%d\ndrafts=%d\nuncertain=%d\n", n, drafts + 0, uncertain + 0 > (WORK "/counts")
  printf "volume_diff=%d\ntrading_value_diff=%d\nvolume_uncertain=%d\ntrading_value_uncertain=%d\n", nonprice_diff["volume"] + 0, nonprice_diff["trading_value"] + 0, nonprice_uncertain["volume"] + 0, nonprice_uncertain["trading_value"] + 0 > (WORK "/counts")
  printf "investor_trend_mismatch=%d\nshort_sale_domestic_mismatch=%d\n", other["investor_trend"] + 0, other["short_sale_domestic"] + 0 > (WORK "/counts")
}
' src=stocks "$RUN2/stocks.tsv" src=k1 "$RUN1/kis_daily.tsv" src=k2 "$RUN2/kis_daily.tsv" \
  src=db "$RUN2/db_daily.tsv" src=pairs "$RUN2/pairs.tsv" || die "병합 실패"

get() { awk -F= -v k="$1" '$1 == k { print $2 }' "$WORK/counts"; }
PAIRS="$(get pairs)"
DRAFTS="$(get drafts)"
UNCERTAIN="$(get uncertain)"
[[ $PAIRS =~ ^[0-9]+$ && $DRAFTS =~ ^[0-9]+$ && $UNCERTAIN =~ ^[0-9]+$ ]] || die "집계 실패"
[ "$PAIRS" -gt 0 ] || die "구간 [$FROM, $TO]에 DB 행이 0건 — 구간이나 진단 경계를 확인"

{
  echo "-- SPEC-COLLECTOR-AFTERMKT-002 전환 정정 초안(daily_ohlcv 가격 4컬럼만). 이 파일을 그대로 실행하지 않는다."
  echo "-- 구간: [$FROM, $TO]"
  echo "-- 1차 조회: $AT1 / 2차 조회: $AT2"
  echo "-- 절차: 정적 검사 -> 드라이런(ROLLBACK, ROW_COUNT 1:1) -> 사용자 승인 -> COMMIT -> 재진단"
  if [ -f "$WORK/draft.body" ]; then cat "$WORK/draft.body"; fi
} >"$WORK/price-update-draft.sql"
rm -f "$WORK/draft.body"
awk -F'\t' 'NR == 1 || $4 == "기준 불확정"' "$WORK/price-pairs.tsv" >"$WORK/uncertain.tsv"

{
  echo "# 전환 정정 초안 리포트 (SPEC-COLLECTOR-AFTERMKT-002)"
  echo
  echo "- 구간: [$FROM, $TO]"
  echo "- 1차 조회: $AT1 (경계 B $B1, $RUN1)"
  echo "- 2차 조회: $AT2 (경계 B $B2, $RUN2)"
  echo "- DB 값: 2차 진단의 db_daily.tsv"
  echo
  echo "## 가격 4컬럼"
  echo
  awk -F'\t' 'NR > 1 { c[$4]++ } END { for (k in c) printf "- %s: %d\n", k, c[k] }' "$WORK/price-pairs.tsv" | sort
  echo "- 전체 쌍: $PAIRS / UPDATE 초안 문: $DRAFTS / 기준 불확정: $UNCERTAIN"
  if [ "$UNCERTAIN" -gt 0 ]; then
    echo "- **가격 기준 불확정이 0이 아니다.** 해당 쌍은 초안에 없고 uncertain.tsv에 있다. 사용자 결정 전에는 COMMIT 대상이 아니다(AC-AM2-017)."
  fi
  echo
  echo "## 가격 외 (보고만, OQ-3)"
  echo
  awk -F= '$1 != "pairs" && $1 != "drafts" && $1 != "uncertain" { printf "- %s: %s\n", $1, $2 }' "$WORK/counts"
} >"$WORK/report.md"
rm -f "$WORK/counts"

trap - EXIT
mv "$WORK" "$FINAL"
echo "초안 완료: $FINAL/report.md (UPDATE $DRAFTS, 기준 불확정 $UNCERTAIN)"
if [ "$DRAFTS" -gt 0 ]; then exit 1; fi
exit 0
```

## 6. 정정 (REQ-AM2-016(b), 실행마다 사용자 승인)

### 6.1 정적 검사

[RUNBOOK-krx-aftermkt-final-diff.md](RUNBOOK-krx-aftermkt-final-diff.md) 10절의 `static-check` 블록을 초안 경로로 실행하고, 아래 가격 전용 검사를 더합니다.

```bash price-only-check
f="$1"
awk '/^[[:space:]]*UPDATE /{
  n++
  if ($2 != "daily_ohlcv") bad++
  split($0, part, " WHERE "); assign = part[1]; sub(/^.* SET /, "", assign)
  m = split(assign, a, ", ")
  for (i = 1; i <= m; i++) { split(a[i], kv, " = "); if (kv[1] !~ /^(open_price|high_price|low_price|close_price|updated_at)$/) bad++ }
}
END { printf "UPDATE 문: %d, 가격 외 SET 또는 다른 테이블: %d\n", n, bad + 0 }' "$f"
```

통과 조건: DELETE 0, UPDATE 문 수 = 조건 충족 수(`static-check`), 가격 외 SET 0(`price-only-check`). 하나라도 어긋나면 멈춥니다.

### 6.2 root 접속 방식

정정은 앱 계정이 아니라 root로 합니다(앱에는 UPDATE 권한이 없습니다, ADR-025/026). 이 절차는 사람이 한 번 손으로 하는 root 작업이므로, 자동화 경로와 달리 **컨테이너 안에서 변수를 풀어 쓰는 방식**을 씁니다(수동 root 1회성 작업의 확정 관례, SPEC-INFRA-DB-BACKUP-001 v0.3.0 이후). 자동화·스크립트 경로(백업, Flyway, 진단 스크립트)만 `--defaults-extra-file`(600 권한 cnf)을 씁니다. root용 cnf 파일을 새로 만들지 않습니다. 비밀번호가 담긴 파일이 하나 더 생기는 만큼 유출 표면이 늘기 때문입니다.

```bash
docker exec -i aaa-mysql bash -c 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" mysql -uroot -N -B aaa'
```

- `$MYSQL_ROOT_PASSWORD`는 호스트가 아니라 **컨테이너 안**의 셸이 풉니다. 호스트에서 풀면 값이 비어 `Access denied ... (using password: NO)`가 됩니다.
- `-p"$MYSQL_ROOT_PASSWORD"`는 쓰지 않습니다. 값이 `ps`·`docker top`에 드러납니다. `MYSQL_PWD`는 mysql이 내부에서 읽으므로 인자에 나타나지 않고, `docker exec -e MYSQL_PWD=...`처럼 호스트에서 주입하는 방식도 `docker inspect`에 드러나므로 쓰지 않습니다.
- 사람이 비밀번호를 입력할 필요가 없고, 에이전트도 값을 읽거나 출력하지 않습니다. `.env`·`secrets/` 파일을 열거나 `source`하지 않으며, 변수가 설정돼 있는지만 `[ -n "$MYSQL_ROOT_PASSWORD" ]`로 확인합니다.
- 실행 전에 한 번 확인합니다.

```bash
docker exec aaa-mysql bash -c '[ -n "$MYSQL_ROOT_PASSWORD" ] && echo set || echo unset'
```

`unset`이면 멈추고 사용자에게 알립니다.

### 6.3 드라이런 (ROLLBACK)

UPDATE마다 `ROW_COUNT()`를 찍고 끝에서 되돌립니다. 모든 값이 1이고 개수가 초안 문 수와 같아야 합니다.

```bash
D="$HOME/aftermkt2/draft/price-여기에_시각"
awk '/^UPDATE /{ print; print "SELECT ROW_COUNT();"; next } { print }' "$D/price-update-draft.sql" > "$D/rowcount.sql"
{ echo "START TRANSACTION;"; cat "$D/rowcount.sql"; echo "ROLLBACK;"; } \
  | docker exec -i aaa-mysql bash -c 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" mysql -uroot -N -B aaa' > "$D/dryrun.out" 2> "$D/dryrun.err"
echo "exit=$?"
echo "stderr 줄수: $(wc -l < "$D/dryrun.err")"
echo "초안 문: $(grep -c '^UPDATE ' "$D/price-update-draft.sql")"
awk '{ n++; if ($1 != 1) bad++ } END { printf "ROW_COUNT 행: %d, 1이 아닌 행: %d\n", n, bad + 0 }' "$D/dryrun.out"
```

`mysql` 클라이언트는 배치 모드에서 첫 오류에 멈추고, 그 경우 `COMMIT`에 닿지 않아 트랜잭션이 되돌려집니다.

### 6.4 COMMIT

드라이런 결과(초안 문 수, ROW_COUNT 1:1)를 사용자에게 본문으로 보고하고 **승인을 받은 뒤** 실행합니다. 실행 시작 시각을 기록합니다.

```bash
TZ=Asia/Seoul date '+%F %T %Z' | tee "$D/commit-started-at.txt"
{ echo "START TRANSACTION;"; cat "$D/rowcount.sql"; echo "COMMIT;"; } \
  | docker exec -i aaa-mysql bash -c 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" mysql -uroot -N -B aaa' > "$D/commit.out" 2> "$D/commit.err"
echo "exit=$?"
echo "stderr 줄수: $(wc -l < "$D/commit.err")"
awk '{ n++; if ($1 != 1) bad++ } END { printf "ROW_COUNT 행: %d, 1이 아닌 행: %d\n", n, bad + 0 }' "$D/commit.out"
```

COMMIT에서 ROW_COUNT가 0인 문이 있으면 드라이런 뒤 그 행이 바뀐 것입니다. CAS 조건 때문에 그 행은 덮어쓰지 않았으므로, 6.5 재진단에서 남은 차이로 드러납니다. 다시 초안부터 만듭니다.

### 6.5 재진단과 범위 밖 갱신 확인

5.2의 진단을 한 번 더 실행하고(3차), 2차와 3차를 `price-draft.sh`로 합칩니다. **UPDATE 초안 문 0, 가격 기준 불확정 0**이어야 합니다.

범위 밖 갱신이 없는지 SELECT 계정으로 확인합니다. 정정 전에 있던 행 중 실행 시작 뒤 `updated_at`이 바뀐 행은 모두 범위 안이어야 합니다.

```sql
SELECT COUNT(*) FROM daily_ohlcv
WHERE updated_at >= '여기에_COMMIT_시작_시각' AND created_at < '여기에_COMMIT_시작_시각'
  AND trade_date NOT BETWEEN '2026-12-11' AND '여기에_X-1';
```

기대: 0.

### 6.6 정리

6.2 방식은 비밀번호 파일을 만들지 않으므로 지울 것이 없습니다. NAS의 작업 디렉터리(`$HOME/aftermkt2/`)는 7절의 증거 보관을 마친 뒤 사용자 판단으로 지웁니다.

## 7. 증거 보관

`.moai/reports/aftermkt-002/transition/`에 둡니다(REQ-AM2-017).

| 항목 | 출처 |
|------|------|
| 정정 전 스냅샷 | 1차·2차 진단의 `db_daily.tsv`(정정 전 DB 값) |
| 차이 리포트 | `price-draft.sh`의 `report.md`, `price-pairs.tsv`, `uncertain.tsv` |
| UPDATE SQL | `price-update-draft.sql` |
| 정적 검사 출력 | 6.1 두 블록의 출력 |
| 드라이런·COMMIT 출력 | `dryrun.out`, `commit.out`, `commit-started-at.txt` |
| 재진단 | 3차 진단 `report.md`, 2차·3차 `price-draft.sh` 결과, 6.5 SQL 결과 |
| 승인 기록 | 실행마다 사용자 승인 시각과 범위 |
| 스크립트 해시 | `domestic-final-diff.sh`·`price-draft.sh`의 런북 커밋과 SHA-256 |

```bash
ssh nas-ugreen 'tar -C ~/aftermkt2 -cf - read1 read2 draft' | tar -xf - -C .moai/reports/aftermkt-002/transition/
```

## 8. 정정 검증 뒤 불일치 알림 반영

6.5가 통과한 뒤에만 aaa-infra (나) 커밋을 push합니다. 반영 시각을 기록합니다. 이 시각은 6.5 통과 시각보다 뒤여야 합니다(AC-AM2-013).

정정 전에 반영하면 전환기 행이 14일 재조회 때마다 불일치로 잡혀 매일 알림이 울립니다.

## 9. 파생 산출물 (REQ-AM2-018)

틀린 종가로 만들어진 신호·밴드·커브·등급·스트림 이벤트·학습 산출물은 **다시 만들거나 고치지 않습니다.** 영향 거래일 범위만 `.moai/reports/aftermkt-002/derived-impact.md`에 기록합니다. 범위는 [2026-12-11, X−1]이고, 거기서 파생된 산출물의 생성 시각 범위를 함께 적습니다.

## 10. 배포 후 5실행일 관측 (AC-AM2-018)

X+1부터 첫 5개 실행일 동안 매일 확인합니다.

| 확인 | 기대 |
|------|------|
| B-1·B-4·B-5 발화 | 0 (07:30 판정) |
| `CollectorDomesticConfirmedDateSkipped` 발화 | 0 |
| `aaa_collector_daily_ohlcv_mismatch_total{path="chain"}` 증가 | 0 (정정 전이면 전환기 행 때문에 늘 수 있음 — 8절 이후부터 판정) |
| 수집 값 대조 | 확정 게이트와 같은 판정 원칙(같은 날 15:35~16:00·20:20 이후 읽기 + 두 번째 다음 개장일 재조회 일치)으로 가격·거래량 불일치 0 |
| 백필이 미확정 봉을 쓰지 않음 | 아래 SQL 결과 0 |

수집 값 대조는 확정 게이트 측정 도구를 이 기간에도 유지해서 합니다.

백필(02:00, 주말) 포함 모든 경로에서 `trade_date > C(created_at)`인 행이 없어야 합니다. C(t)는 "07:00이 지난 가장 최근 개장일의 직전 개장일"입니다. 아래는 `daily_ohlcv`용이며, `investor_trend`·`short_sale_domestic`은 테이블 이름만 바꿔 같은 식으로 봅니다. 모든 실행일의 실행 시각을 07:00으로 가정합니다(OQ-1에서 일부 실행일을 늦추기로 했다면 그 시각으로 바꿉니다).

```sql
SELECT o.stock_id, o.trade_date, o.created_at
FROM daily_ohlcv o JOIN stocks s ON s.id = o.stock_id
WHERE s.market IN ('KOSPI','KOSDAQ','KRX') AND s.asset_type IN ('STOCK','ETF','ETN','COMMODITY')
  AND o.created_at >= '여기에_X+1 00:00:00'
  AND o.trade_date > (
    SELECT MAX(c2.cal_date) FROM market_calendar c2
    WHERE c2.calendar_code = 'KRX' AND c2.is_open = 1
      AND c2.cal_date < (
        SELECT MAX(c1.cal_date) FROM market_calendar c1
        WHERE c1.calendar_code = 'KRX' AND c1.is_open = 1
          AND TIMESTAMP(c1.cal_date, '07:00:00') <= o.created_at));
```

## 11. 알려진 한계

- 지난 거래일의 기준은 "사후 두 번 조회 일치"뿐입니다. 어떤 종목이 영구히 복귀하지 않으면 두 조회가 모두 틀려도 일치합니다(plan.md R13). 앞으로의 거래일은 같은 날 15:35 읽기로 교차 확인합니다.
- `price-draft.sh`는 저장소에 파일로 커밋하지 않으며 단위 테스트가 없습니다. 작성 시점에 가짜 입력으로만 시험했습니다. 실제 진단 산출물 형식이 바뀌면 이 단계가 실행 오류로 끝나도록 입력 검사를 두었지만, 형식 변경을 모두 잡지는 못합니다.
- 3·4·10절의 VictoriaMetrics·vmalert 조회 명령과 10절 SQL은 이 런북 작성 시점에 운영 환경에서 실행해 보지 않았습니다. 첫 실행 결과를 이 런북에 반영합니다.
