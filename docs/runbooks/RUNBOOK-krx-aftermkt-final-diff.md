# KRX 애프터마켓 오염 구간 진단 런북

> 근거: SPEC-COLLECTOR-AFTERMKT-001 REQ-AMK-010~013, Task T-007
>
> 국내 `daily_ohlcv`·`investor_trend`·`short_sale_domestic`의 저장값을 KIS `J`(KRX 단독) 현재값과 대조합니다. **DB에는 `SELECT`만 보내고, UPDATE 문은 파일로만 만듭니다.** 정정 실행은 이 런북의 범위가 아닙니다(T-009, 사용자 승인 필수).

진단 대상은 [2026-08-03, 2026-08-06] 전체와 [2026-09-14, B]입니다. B는 배포 후 첫 21:00 수집 거래일의 직전 거래일입니다.

## 1. 선행조건

실행 전에 다음을 모두 확인합니다.

- AC-013 첫 거래일 대조 통과(REQ-AMK-013(a))
- AC-004b 통과 — T0R 소급 정정 배치가 제거된 배포가 확인됨(REQ-AMK-013(b))
- 이 런북 커밋이 aaa-infra `origin/main`에 있음(3절에서 시각까지 기록)
- 실행 시간대: KST 09:00 이후이고 19:30~22:00 밖. collector 수집 배치와 같은 KIS 키를 쓰기 때문입니다. 09:00 전에 투자자 TR의 과거일 조회가 되는지는 확인되지 않았습니다.

## 2. 실행 위치와 도구

실행 위치는 NAS입니다. 추출한 스크립트는 CD가 동기화하는 경로(`scripts/`·`config/`) **밖**의 작업 디렉터리(예: `~/aftermkt-diag`)에 둡니다.

| 도구 | 용도 |
|------|------|
| `bash`, `awk`, `curl`, `jq` | 스크립트 본체 |
| `docker` | Redis의 KIS 토큰 읽기, (필요하면) 컨테이너 안 `mysql` 실행 |
| `mysql` 클라이언트 | NAS 호스트에 없으면 `DIAG_MYSQL_CONTAINER`로 컨테이너 안 클라이언트를 씀 |
| `shasum` 또는 `sha256sum` | 실행본 해시 |

NAS는 Linux를 전제합니다. NAS 호스트에 `mysql`·`shasum`이 있는지는 확인하지 않았습니다. NAS 호스트에 `git`이 있다고 가정하지 않습니다.

## 3. 추출과 해시 기록 (로컬, `aaa/` 루트)

런북 커밋에서 스크립트 블록을 뽑고 SHA-256을 계산합니다.

```bash
git -C aaa-infra fetch origin main
COMMIT="$(git -C aaa-infra log -n 1 --format=%H origin/main -- docs/runbooks/RUNBOOK-krx-aftermkt-final-diff.md)"
echo "$COMMIT"
git -C aaa-infra show "$COMMIT:docs/runbooks/RUNBOOK-krx-aftermkt-final-diff.md" \
  | awk '/^```bash domestic-final-diff\.sh$/{f=1;next} f&&/^```$/{exit} f' > domestic-final-diff.sh
shasum -a 256 domestic-final-diff.sh
```

NAS로 옮긴 뒤 NAS에서 다시 계산해 두 값이 같은지 확인합니다. 다르면 실행하지 않습니다.

```bash
cat domestic-final-diff.sh | ssh nas-ugreen 'mkdir -p ~/aftermkt-diag && cat > ~/aftermkt-diag/domestic-final-diff.sh'
ssh nas-ugreen 'shasum -a 256 ~/aftermkt-diag/domestic-final-diff.sh'   # shasum이 없으면 sha256sum
```

**진단을 실행하기 직전에** 다음을 실행하고 명령과 출력을 실행 기록에 남깁니다(AC-011(8)(v)). 출력에 `origin/main`이 있어야 하고, 여기서 찍은 시각이 리포트 머리말의 실행 시각보다 앞서야 합니다.

```bash
git -C aaa-infra fetch origin main
git -C aaa-infra branch -r --contains "$COMMIT"
TZ=Asia/Seoul date '+%F %T %Z'
```

## 4. 환경 준비 (NAS, 사람이 직접 입력)

비밀값은 export한 환경변수와 600 권한 cnf로만 넘깁니다. `.env` 파일을 열거나 `source`하지 않고, git에 없는 파일(`api-specs/probe/_common.sh` 등)도 `source`하지 않습니다. 에이전트가 이 값을 대신 입력하지 않습니다.

```bash
bash
umask 077
cd ~/aftermkt-diag
read -rsp 'KIS appkey(isa): ' KIS_ACCT_ISA_APP_KEY; echo
read -rsp 'KIS appsecret(isa): ' KIS_ACCT_ISA_APP_SECRET; echo
export KIS_ACCT_ISA_APP_KEY KIS_ACCT_ISA_APP_SECRET
export KIS_BASE_URL=https://openapi.koreainvestment.com:9443
export DB_HOST=127.0.0.1 DB_PORT=3306 DB_NAME=aaa
export DB_USER=여기에_SELECT_권한_계정
```

DB 비밀번호 cnf는 둘 중 한 가지 방식으로 만듭니다.

```bash
# (가) NAS 호스트에 mysql 클라이언트가 있을 때
export MYSQL_DEFAULTS_EXTRA_FILE="$HOME/aftermkt-diag/db.cnf"
read -rsp 'DB password: ' pw; echo
printf '[client]\npassword="%s"\n' "$pw" > "$MYSQL_DEFAULTS_EXTRA_FILE"; unset pw
chmod 600 "$MYSQL_DEFAULTS_EXTRA_FILE"

# (나) 호스트에 없을 때 — cnf를 컨테이너 안에 만든다
export DIAG_MYSQL_CONTAINER=aaa-mysql
export DB_HOST=localhost                 # 컨테이너 안에서는 소켓으로 접속
export MYSQL_DEFAULTS_EXTRA_FILE=/tmp/aftermkt-diag.cnf
read -rsp 'DB password: ' pw; echo
printf '[client]\npassword="%s"\n' "$pw" \
  | docker exec -i "$DIAG_MYSQL_CONTAINER" sh -c 'umask 077; cat > /tmp/aftermkt-diag.cnf'
unset pw
```

KIS 접근 토큰은 새로 발급하지 않고 collector가 Redis에 둔 값(`cache:kis:token:isa`)을 읽습니다. `api-specs/probe/kis-probe.sh`와 같은 방식이며, appkey는 토큰과 같은 `isa` 계정의 것이어야 합니다.

## 5. 실행

### 5.1 입력

| 옵션 | 환경변수 | 필수 | 내용 |
|------|----------|------|------|
| `-b` | `DIAG_BOUNDARY_DATE` | 예 | 경계 B, `YYYY-MM-DD`. 2026-09-14 이상, 오늘 이전의 KRX 개장일 |
| `-c` | `DIAG_RUNBOOK_COMMIT` | 예 | 3절의 `$COMMIT`. 40자 소문자 16진수 |
| `-o` | `DIAG_OUTPUT_DIR` | 예 | 출력 디렉터리 |
| `-d` | `DIAG_DEPLOY_COMPLETED_AT` | 아니오 | T-014가 기록한 배포 완료 시각(KST, `YYYY-MM-DD HH:MM`). 없으면 배포 창 점검을 하지 않고 리포트에 그렇게 적음 |

조정값(선택): `DIAG_CALL_INTERVAL`(KIS 호출 간격 초, 기본 0.2), `DIAG_MAX_ATTEMPTS`(기본 6), `DIAG_RETRY_WAIT`(초, 기본 2), `KIS_TOKEN_ALIAS`(기본 `isa`), `DIAG_REDIS_CONTAINER`(기본 `aaa-redis`).

### 5.2 환경변수 누락 확인 실행 (AC-010(f))

DB·KIS를 호출하기 전에 끝나야 하며, 종료 코드는 2이고 파일이 생기지 않아야 합니다. 표준 오류에 `DB_USER 미설정`이 보여야 합니다. 커밋 해시 자리를 실제 값으로 바꾸지 않으면 해시 형식 검사에서 먼저 끝나므로 확인이 되지 않습니다.

```bash
env -u DB_USER bash domestic-final-diff.sh -b 2026-09-14 -c "여기에_40자_커밋" -o ./out-envcheck; echo "exit=$?"
ls ./out-envcheck 2>/dev/null
```

### 5.3 본 실행

```bash
bash domestic-final-diff.sh -b "여기에_B" -c "여기에_40자_커밋" -o "$HOME/aftermkt-diag/out" \
  -d "여기에_배포_완료_시각"
echo "exit=$?"
```

배포 완료 시각 기록이 없으면 `-d`를 빼고 실행합니다. 이 경우 리포트에는 배포 창을 점검하지 않았다고 남습니다.

KIS 호출은 대략 `종목 수 × 개장일 수 × 2`(투자자·공매도는 날짜별 1회)에 일봉·기준선 조회를 더한 만큼입니다. 진행 상황은 종목 단위로 표준 오류에 찍힙니다. SSH가 끊기지 않게 `nohup`이나 `tmux`에서 실행하는 편이 안전합니다. 중간에 실패하면 이어받기 없이 처음부터 다시 실행합니다.

## 6. 종료 코드

| 코드 | 뜻 |
|------|----|
| 0 | 리포트의 불일치 합계가 0 |
| 1 | 불일치 합계가 1 이상 |
| 2 | 실행 오류(입력·환경변수 누락, 조회 실패, 중단 등). 리포트와 UPDATE 초안을 남기지 않음 |

`0`·`1`이 아닌 코드는 모두 실행 오류로 취급합니다. **오류를 "불일치 0"으로 읽지 않습니다.**

## 7. 산출물

`<출력 디렉터리>/run-<KST 시각>/`에 생깁니다.

| 파일 | 내용 |
|------|------|
| `report.md` | 머리말(런북 커밋·실행본 SHA-256·B·실행 시각), 분류 합계, 08-03..08-06 소계, 배포 창 점검 |
| `update-draft.sql` | UPDATE 초안. 자동 실행 금지 |
| `pairs.tsv` | (종목, 날짜, 테이블)마다 분류·사유·변경 컬럼·보류 컬럼 |
| `excluded-held.tsv` | 제외·보류가 있는 쌍만 추린 목록 |
| `calls.log` | KIS 호출 기록(TR, 종목, anchor, 대상 날짜) |
| `db_*.tsv`, `kis_*.tsv` | 대조에 쓴 DB 값과 KIS 값 |
| `flags.tsv` | E4-b 기준선 편차 종목 |

## 8. 스크립트

아래 블록이 `domestic-final-diff.sh` 전문입니다. 문서 안의 표시된 블록은 이것 하나입니다.

```bash domestic-final-diff.sh
#!/usr/bin/env bash
# domestic-final-diff.sh — SPEC-COLLECTOR-AFTERMKT-001 T-007 (REQ-AMK-010~012)
# 국내 일봉·수급 저장값과 KIS J 현재값의 read-only 대조. DB에는 SELECT만 보내고
# UPDATE 초안은 파일로만 만든다. 실행 환경: NAS(Linux).
# 종료 코드: 0=불일치 0, 1=불일치 있음, 2=실행 오류.
set -euo pipefail
export LC_ALL=C
umask 077

DONE=0
WORK=""
on_exit() {
  local rc=$?
  if [ -n "$WORK" ] && [ -d "$WORK" ]; then rm -rf "$WORK"; fi
  if [ "$DONE" != 1 ]; then
    echo "실행 오류: 리포트와 UPDATE 초안을 남기지 않았습니다(종료 코드 2, 직전 rc=$rc)." >&2
    exit 2
  fi
}
trap on_exit EXIT
trap 'exit 2' HUP INT TERM

die() { echo "ERROR: $*" >&2; exit 2; }

# ---------------------------------------------------------------------------
# 1. 입력·환경 검사 (DB·KIS 호출 전에 끝난다)
# ---------------------------------------------------------------------------
BOUNDARY="${DIAG_BOUNDARY_DATE:-}"
COMMIT="${DIAG_RUNBOOK_COMMIT:-}"
OUT="${DIAG_OUTPUT_DIR:-}"
DEPLOYED="${DIAG_DEPLOY_COMPLETED_AT:-}"
while getopts ':b:c:o:d:' opt; do
  case "$opt" in
    b) BOUNDARY="$OPTARG" ;;
    c) COMMIT="$OPTARG" ;;
    o) OUT="$OPTARG" ;;
    d) DEPLOYED="$OPTARG" ;;
    *) die "알 수 없는 옵션이거나 값이 없음: -$OPTARG" ;;
  esac
done
shift $((OPTIND - 1))
[ $# -eq 0 ] || die "해석할 수 없는 인자: $*"

[ -n "$BOUNDARY" ] || die "경계 B 누락(-b 또는 DIAG_BOUNDARY_DATE)"
[[ $BOUNDARY =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || die "경계 B 형식 오류(YYYY-MM-DD): $BOUNDARY"
year=$((10#${BOUNDARY:0:4}))
month=$((10#${BOUNDARY:5:2}))
day=$((10#${BOUNDARY:8:2}))
days_in_month=31
case "$month" in
  4 | 6 | 9 | 11) days_in_month=30 ;;
  2)
    days_in_month=28
    if ((year % 4 == 0 && year % 100 != 0 || year % 400 == 0)); then days_in_month=29; fi
    ;;
esac
((month >= 1 && month <= 12 && day >= 1 && day <= days_in_month)) || die "없는 날짜: $BOUNDARY"
[[ ! $BOUNDARY < "2026-09-14" ]] || die "경계 B는 2026-09-14 이상이어야 함: $BOUNDARY"
TODAY="$(TZ=Asia/Seoul date +%F)"
[[ $BOUNDARY < $TODAY ]] || die "경계 B는 오늘($TODAY) 이전이어야 함: $BOUNDARY"

[ -n "$COMMIT" ] || die "런북 커밋 해시 누락(-c 또는 DIAG_RUNBOOK_COMMIT)"
[[ $COMMIT =~ ^[0-9a-f]{40}$ ]] || die "런북 커밋 해시 형식 오류(40자 소문자 16진수)"
[ -n "$OUT" ] || die "출력 디렉터리 누락(-o 또는 DIAG_OUTPUT_DIR)"
if [ -n "$DEPLOYED" ]; then
  [[ $DEPLOYED =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}\ [0-9]{2}:[0-9]{2}$ ]] ||
    die "배포 완료 시각 형식 오류('YYYY-MM-DD HH:MM', KST)"
fi

for name in KIS_BASE_URL DB_HOST DB_PORT DB_NAME DB_USER MYSQL_DEFAULTS_EXTRA_FILE; do
  [ -n "${!name:-}" ] || die "$name 미설정"
done
APPKEY="${KIS_PROBE_APP_KEY:-${KIS_ACCT_ISA_APP_KEY:-}}"
APPSECRET="${KIS_PROBE_APP_SECRET:-${KIS_ACCT_ISA_APP_SECRET:-}}"
[ -n "$APPKEY" ] || die "KIS_ACCT_ISA_APP_KEY(또는 KIS_PROBE_APP_KEY) 미설정"
[ -n "$APPSECRET" ] || die "KIS_ACCT_ISA_APP_SECRET(또는 KIS_PROBE_APP_SECRET) 미설정"

CALL_INTERVAL="${DIAG_CALL_INTERVAL:-0.2}"
RETRY_WAIT="${DIAG_RETRY_WAIT:-2}"
MAX_ATTEMPTS="${DIAG_MAX_ATTEMPTS:-6}"
[[ $CALL_INTERVAL =~ ^[0-9]+(\.[0-9]+)?$ ]] || die "DIAG_CALL_INTERVAL 형식 오류"
[[ $RETRY_WAIT =~ ^[0-9]+(\.[0-9]+)?$ ]] || die "DIAG_RETRY_WAIT 형식 오류"
[[ $MAX_ATTEMPTS =~ ^[1-9][0-9]*$ ]] || die "DIAG_MAX_ATTEMPTS 형식 오류"
MYSQL_CONTAINER="${DIAG_MYSQL_CONTAINER:-}"
REDIS_CONTAINER="${DIAG_REDIS_CONTAINER:-aaa-redis}"
TOKEN_ALIAS="${KIS_TOKEN_ALIAS:-isa}"

for tool in curl jq awk docker; do
  command -v "$tool" >/dev/null 2>&1 || die "필요한 도구 없음: $tool"
done
if [ -n "$MYSQL_CONTAINER" ]; then
  cnf_mode="$(docker exec "$MYSQL_CONTAINER" ls -ldL "$MYSQL_DEFAULTS_EXTRA_FILE" | cut -c5-10)" ||
    die "컨테이너 안 cnf 확인 실패: $MYSQL_DEFAULTS_EXTRA_FILE"
else
  command -v mysql >/dev/null 2>&1 || die "mysql 클라이언트 없음(DIAG_MYSQL_CONTAINER 사용 검토)"
  [ -f "$MYSQL_DEFAULTS_EXTRA_FILE" ] || die "cnf 파일 없음: $MYSQL_DEFAULTS_EXTRA_FILE"
  cnf_mode="$(ls -ldL "$MYSQL_DEFAULTS_EXTRA_FILE" | cut -c5-10)"
fi
[ "$cnf_mode" = "------" ] || die "cnf 권한은 600이어야 함(그룹·기타 권한 제거)"

SELF="${BASH_SOURCE[0]}"
if command -v shasum >/dev/null 2>&1; then
  SHA_COMMAND="shasum -a 256"
  SCRIPT_SHA="$(shasum -a 256 "$SELF" | awk '{print $1}')"
else
  SHA_COMMAND="sha256sum"
  SCRIPT_SHA="$(sha256sum "$SELF" | awk '{print $1}')"
fi
[[ $SCRIPT_SHA =~ ^[0-9a-f]{64}$ ]] || die "실행본 SHA-256 계산 실패"
STARTED_AT="$(TZ=Asia/Seoul date '+%Y-%m-%d %H:%M:%S KST')"

mkdir -p "$OUT"
WORK="$(mktemp -d "$OUT/.work.XXXXXX")"

# ---------------------------------------------------------------------------
# 2. DB 조회 — SELECT만. 비밀번호는 --defaults-extra-file로만 전달
# ---------------------------------------------------------------------------
db_select() { # $1=SQL $2=출력 파일
  case "$1" in
    "SELECT "*) ;;
    *) die "SELECT가 아닌 SQL은 보내지 않는다" ;;
  esac
  if [ -n "$MYSQL_CONTAINER" ]; then
    printf '%s\n' "$1" | docker exec -i "$MYSQL_CONTAINER" mysql \
      --defaults-extra-file="$MYSQL_DEFAULTS_EXTRA_FILE" \
      -h "$DB_HOST" -P "$DB_PORT" -u "$DB_USER" -N -B "$DB_NAME" >"$2" || die "DB 조회 실패: $(basename "$2")"
  else
    printf '%s\n' "$1" | mysql --defaults-extra-file="$MYSQL_DEFAULTS_EXTRA_FILE" \
      -h "$DB_HOST" -P "$DB_PORT" -u "$DB_USER" -N -B "$DB_NAME" >"$2" || die "DB 조회 실패: $(basename "$2")"
  fi
}

DOMESTIC="'KOSPI','KOSDAQ','KRX'"

# 개장일: 날짜, yyyymmdd, 14일 전(수집기의 조회창 시작), 구간(I1/BASE/I2)
db_select "SELECT DATE_FORMAT(cal_date,'%Y-%m-%d'), DATE_FORMAT(cal_date,'%Y%m%d'), DATE_FORMAT(DATE_SUB(cal_date, INTERVAL 14 DAY),'%Y%m%d'), CASE WHEN cal_date <= '2026-08-06' THEN 'I1' WHEN cal_date < '2026-09-14' THEN 'BASE' ELSE 'I2' END FROM market_calendar WHERE calendar_code = 'KRX' AND is_open = 1 AND cal_date BETWEEN '2026-08-03' AND '$BOUNDARY' ORDER BY cal_date;" "$WORK/days.tsv"
[ -n "$(awk -F'\t' '$4 == "I1"' "$WORK/days.tsv")" ] || die "market_calendar에 2026-08-03..08-06 개장일이 없음"
[ -n "$(awk -F'\t' -v b="$BOUNDARY" '$1 == b && $4 == "I2"' "$WORK/days.tsv")" ] ||
  die "경계 B가 KRX 개장일이 아니거나 캘린더에 없음: $BOUNDARY"

# 국내 활성 거래 종목 — StockRepository.findAllActiveDomesticTradable()과 같은 조건
db_select "SELECT id, symbol, market, asset_type FROM stocks WHERE active = 1 AND watchlist_removed_at IS NULL AND market IN ($DOMESTIC) AND asset_type IN ('STOCK','ETF','ETN','COMMODITY') ORDER BY id;" "$WORK/stocks.tsv"
STOCK_COUNT="$(awk 'END { print NR }' "$WORK/stocks.tsv")"
[ "$STOCK_COUNT" -gt 0 ] || die "대상 종목이 0건"
[ -z "$(awk -F'\t' '$1 !~ /^[0-9]+$/ || $2 !~ /^[0-9A-Z]+$/' "$WORK/stocks.tsv")" ] ||
  die "stocks의 id 또는 symbol 형식이 예상과 다름"
IDS="$(awk -F'\t' '{ printf "%s%s", (NR > 1 ? "," : ""), $1 }' "$WORK/stocks.tsv")"
WHERE_RANGE="WHERE stock_id IN ($IDS) AND trade_date BETWEEN '2026-08-03' AND '$BOUNDARY'"

db_select "SELECT stock_id, trade_date, open_price, high_price, low_price, close_price, volume, trading_value, DATE(created_at) FROM daily_ohlcv $WHERE_RANGE;" "$WORK/db_daily.tsv"
db_select "SELECT stock_id, trade_date, foreign_net_qty, institution_net_qty, individual_net_qty, foreign_net_value, institution_net_value, individual_net_value, total_volume, total_trading_value FROM investor_trend $WHERE_RANGE;" "$WORK/db_investor.tsv"
db_select "SELECT stock_id, trade_date, short_sell_qty, short_sell_vol_rate, short_sell_amt, short_sell_amt_rate, short_sell_acc_qty, short_sell_acc_amt, short_sell_acc_amt_rate, acml_vol, DATE(created_at) FROM short_sale_domestic $WHERE_RANGE;" "$WORK/db_short.tsv"

# 배포 창 점검(D-OD-19)
if [ -z "$DEPLOYED" ]; then
  DEPLOY_NOTE="점검하지 않음(-d 입력 없음). T-014의 배포 완료 시각을 확인해 다시 실행할 것."
else
  deploy_date="${DEPLOYED% *}"
  deploy_time="${DEPLOYED#* }"
  if [[ ! $deploy_time < "19:00" && $deploy_time < "21:00" ]]; then
    db_select "SELECT COUNT(*), SUM(o.created_at < '$deploy_date 21:00:00'), SUM(o.created_at >= '$deploy_date 21:00:00'), MIN(o.created_at), MAX(o.created_at) FROM daily_ohlcv o JOIN stocks s ON s.id = o.stock_id WHERE s.market IN ($DOMESTIC) AND o.trade_date = '$deploy_date';" "$WORK/deploy.tsv"
    DEPLOY_NOTE="$(awk -F'\t' -v at="$DEPLOYED" -v d="$deploy_date" '
      $1 > 0 { printf "배포 창 위반 의심: 배포 완료 %s KST. %s daily_ohlcv %s행 중 21:00 이전 생성 %s, 21:00 이후 생성 %s (created_at %s ~ %s). B를 다시 정의하지 말고 사용자에게 보고할 것(D-OD-13).", at, d, $1, $2, $3, $4, $5; found = 1 }
      END { if (!found) printf "배포 완료 %s KST는 19:00~21:00 안이지만 %s의 daily_ohlcv 행이 없음(휴장일이면 위반 아님).", at, d }' "$WORK/deploy.tsv")"
  else
    DEPLOY_NOTE="위반 아님: 배포 완료 $DEPLOYED KST는 19:00~21:00 밖."
  fi
fi

# ---------------------------------------------------------------------------
# 3. KIS 조회 — 시장 코드 J 고정. 헤더는 curl --config - (프로세스 인자 비노출)
# ---------------------------------------------------------------------------
load_token() {
  TOKEN="$(docker exec "$REDIS_CONTAINER" redis-cli --user admin --raw get "cache:kis:token:$TOKEN_ALIAS")" ||
    die "Redis 토큰 조회 실패"
  case "$TOKEN" in
    "" | *[[:space:]]*) die "Redis에 KIS 토큰이 없거나 조회 실패(collector 상태 확인)" ;;
  esac
}

kis_get() { # $1=경로 $2=쿼리 $3=TR ID. 응답은 $WORK/resp.json
  local attempt=1 code detail
  while :; do
    rm -f "$WORK/resp.json"
    code="$(printf 'url = "%s%s?%s"\nheader = "content-type: application/json; charset=utf-8"\nheader = "authorization: Bearer %s"\nheader = "appkey: %s"\nheader = "appsecret: %s"\nheader = "tr_id: %s"\nheader = "custtype: P"\n' \
      "$KIS_BASE_URL" "$1" "$2" "$TOKEN" "$APPKEY" "$APPSECRET" "$3" |
      curl -sS --max-time 30 -o "$WORK/resp.json" -w '%{http_code}' --config -)" || code="curl-error"
    if [ "$code" = 200 ] && jq -e '.rt_cd == "0" and (.output2 | type == "array")' "$WORK/resp.json" >/dev/null 2>&1; then
      break
    fi
    if [ "$attempt" -ge "$MAX_ATTEMPTS" ]; then
      detail="$(jq -r '"rt_cd=\(.rt_cd) msg_cd=\(.msg_cd) msg1=\(.msg1)"' "$WORK/resp.json" 2>/dev/null || echo '본문 해석 불가')"
      die "KIS 조회 실패($3, $2): http=$code $detail"
    fi
    attempt=$((attempt + 1))
    sleep "$RETRY_WAIT"
    load_token
  done
  sleep "$CALL_INTERVAL"
}

log_call() { # TR, 종목, anchor|from, 대상|to, 용도
  printf '%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" "$5" >>"$WORK/calls.log"
}

DAILY_PATH="/uapi/domestic-stock/v1/quotations/inquire-daily-itemchartprice"
INVESTOR_PATH="/uapi/domestic-stock/v1/quotations/investor-trade-by-stock-daily"
SHORT_PATH="/uapi/domestic-stock/v1/quotations/daily-short-sale"

fetch_daily() { # 종목 from to
  kis_get "$DAILY_PATH" "FID_COND_MRKT_DIV_CODE=J&FID_INPUT_ISCD=$1&FID_INPUT_DATE_1=$2&FID_INPUT_DATE_2=$3&FID_PERIOD_DIV_CODE=D&FID_ORG_ADJ_PRC=1" FHKST03010100
  log_call FHKST03010100 "$1" "from=$2" "to=$3" range
}
fetch_investor() { # 종목 anchor 대상날짜 용도
  kis_get "$INVESTOR_PATH" "FID_COND_MRKT_DIV_CODE=J&FID_INPUT_ISCD=$1&FID_INPUT_DATE_1=$2&FID_ORG_ADJ_PRC=&FID_ETC_CLS_CODE=1" FHPTJ04160001
  log_call FHPTJ04160001 "$1" "anchor=$2" "target=$3" "$4"
}
fetch_short() { # 종목 from to 용도
  kis_get "$SHORT_PATH" "FID_COND_MRKT_DIV_CODE=J&FID_INPUT_ISCD=$1&FID_INPUT_DATE_1=$2&FID_INPUT_DATE_2=$3" FHPST04830000
  log_call FHPST04830000 "$1" "from=$2" "to=$3" "$4"
}

# 일봉은 개장일 90개 단위로 끊어 조회한다(TR 최대 100건)
awk -F'\t' -v OFS='\t' '
  $4 != "BASE" { if ($4 != iv || n == 90) { if (n) print from, to; iv = $4; from = $2; n = 0 } to = $2; n++ }
  END { if (n) print from, to }' "$WORK/days.tsv" >"$WORK/chunks.tsv"
BASE_FIRST="$(awk -F'\t' '$4 == "BASE" { print $2; exit }' "$WORK/days.tsv")"
BASE_LAST="$(awk -F'\t' '$4 == "BASE" { last = $2 } END { print last }' "$WORK/days.tsv")"

: >"$WORK/calls.log"
: >"$WORK/kis_daily.tsv"
: >"$WORK/kis_investor.tsv"
: >"$WORK/kis_short.tsv"
: >"$WORK/flags.tsv"
load_token

index=0
while IFS=$'\t' read -r sid symbol _ _ <&3; do
  index=$((index + 1))
  echo "[$index/$STOCK_COUNT] $symbol" >&2

  # 3.1 일봉
  while IFS=$'\t' read -r from to <&4; do
    fetch_daily "$symbol" "$from" "$to"
    jq -r --arg sid "$sid" 'def d: .[0:4] + "-" + .[4:6] + "-" + .[6:8];
      .output2[] | select((.stck_bsop_date // "") != "")
      | [$sid, (.stck_bsop_date | d), .stck_oprc, .stck_hgpr, .stck_lwpr, .stck_clpr, .acml_vol, .acml_tr_pbmn] | @tsv' \
      "$WORK/resp.json" >>"$WORK/kis_daily.tsv"
  done 4<"$WORK/chunks.tsv"

  # 3.2 투자자 — 대상 날짜를 anchor로 1건씩 조회
  awk -F'\t' -v OFS='\t' -v sid="$sid" 'FNR == NR { if ($4 != "BASE") ymd[$1] = $2; next }
    $1 == sid && ($2 in ymd) { print $2, ymd[$2] }' "$WORK/days.tsv" "$WORK/db_investor.tsv" >"$WORK/need.tsv"
  while IFS=$'\t' read -r date ymd <&4; do
    fetch_investor "$symbol" "$ymd" "$date" pair
    jq -r --arg sid "$sid" --arg date "$date" --arg ymd "$ymd" '.output2[] | select(.stck_bsop_date == $ymd)
      | [$sid, $date, .frgn_ntby_qty, .orgn_ntby_qty, .prsn_ntby_qty, .frgn_ntby_tr_pbmn,
         .orgn_ntby_tr_pbmn, .prsn_ntby_tr_pbmn, .acml_vol, .acml_tr_pbmn] | @tsv' \
      "$WORK/resp.json" >>"$WORK/kis_investor.tsv"
  done 4<"$WORK/need.tsv"

  # 3.3 공매도 — 누적 3컬럼이 조회 시작일부터의 합이므로 수집기와 같은 [D-14일, D]로 조회
  awk -F'\t' -v OFS='\t' -v sid="$sid" 'FNR == NR { if ($4 != "BASE") { ymd[$1] = $2; from[$1] = $3 } next }
    $1 == sid && ($2 in ymd) { print $2, ymd[$2], from[$2] }' "$WORK/days.tsv" "$WORK/db_short.tsv" >"$WORK/need.tsv"
  while IFS=$'\t' read -r date ymd from <&4; do
    fetch_short "$symbol" "$from" "$ymd" pair
    jq -r --arg sid "$sid" --arg date "$date" --arg ymd "$ymd" '.output2[] | select(.stck_bsop_date == $ymd)
      | [$sid, $date, .ssts_cntg_qty, .ssts_tr_pbmn, .ssts_tr_pbmn_rlim, .acml_ssts_cntg_qty,
         .acml_ssts_tr_pbmn, .acml_ssts_tr_pbmn_rlim, .acml_vol] | @tsv' \
      "$WORK/resp.json" >>"$WORK/kis_short.tsv"
  done 4<"$WORK/need.tsv"

  # 3.4 E4-b 기준선(2026-08-07~09-11): total_volume·acml_vol이 이미 어긋난 종목인지
  [ -n "$BASE_LAST" ] || continue
  awk -F'\t' -v OFS='\t' -v sid="$sid" 'FNR == NR { if ($4 == "BASE") ymd[$1] = $2; next }
    $1 == sid && ($2 in ymd) { print $2, ymd[$2], $9 }' "$WORK/days.tsv" "$WORK/db_investor.tsv" >"$WORK/base_db.tsv"
  if [ -s "$WORK/base_db.tsv" ]; then
    fetch_investor "$symbol" "$BASE_LAST" - baseline
    jq -r '.output2[] | [.stck_bsop_date, .acml_vol] | @tsv' "$WORK/resp.json" >"$WORK/base_kis.tsv"
    awk -F'\t' -v OFS='\t' 'FNR == NR { kis[$1] = $2; next } ($2 in kis) && kis[$2] != "" && kis[$2] != $3' \
      "$WORK/base_kis.tsv" "$WORK/base_db.tsv" >"$WORK/candidates.tsv"
    # 먼 anchor의 날짜-값 어긋남을 배제하려고 해당 날짜를 anchor로 다시 확인한다
    while IFS=$'\t' read -r date ymd db_volume <&4; do
      fetch_investor "$symbol" "$ymd" "$date" baseline-confirm
      kis_volume="$(jq -r --arg ymd "$ymd" '.output2[] | select(.stck_bsop_date == $ymd) | .acml_vol // ""' "$WORK/resp.json")"
      if [ -n "$kis_volume" ] && [ "$kis_volume" != "$db_volume" ]; then
        printf '%s\t%s\ttotal_volume\t%s\t%s\t%s\n' "$sid" "$symbol" "$date" "$db_volume" "$kis_volume" >>"$WORK/flags.tsv"
        break
      fi
    done 4<"$WORK/candidates.tsv"
  fi
  awk -F'\t' -v OFS='\t' -v sid="$sid" 'FNR == NR { if ($4 == "BASE") ymd[$1] = $2; next }
    $1 == sid && ($2 in ymd) && $10 != "NULL" { print $2, ymd[$2], $10 }' "$WORK/days.tsv" "$WORK/db_short.tsv" >"$WORK/base_db.tsv"
  if [ -s "$WORK/base_db.tsv" ]; then
    fetch_short "$symbol" "$BASE_FIRST" "$BASE_LAST" baseline
    jq -r '.output2[] | select((.stck_bsop_date // "") != "") | [.stck_bsop_date, .acml_vol] | @tsv' \
      "$WORK/resp.json" >"$WORK/base_kis.tsv"
    awk -F'\t' -v OFS='\t' -v sid="$sid" -v symbol="$symbol" 'FNR == NR { kis[$1] = $2; next }
      ($2 in kis) && kis[$2] != "" && kis[$2] != $3 { print sid, symbol, "acml_vol", $1, $3, kis[$2]; exit }' \
      "$WORK/base_kis.tsv" "$WORK/base_db.tsv" >>"$WORK/flags.tsv"
  fi
done 3<"$WORK/stocks.tsv"

# ---------------------------------------------------------------------------
# 4. 분류와 UPDATE 초안
# ---------------------------------------------------------------------------
cat >"$WORK/classify.awk" <<'AWK'
BEGIN {
  FS = "\t"; OFS = "\t"
  split("open_price high_price low_price close_price volume trading_value", DC, " ")
  split("foreign_net_qty institution_net_qty individual_net_qty foreign_net_value institution_net_value individual_net_value total_volume total_trading_value", IC, " ")
  split("short_sell_qty short_sell_vol_rate short_sell_amt short_sell_amt_rate short_sell_acc_qty short_sell_acc_amt short_sell_acc_amt_rate acml_vol", SC, " ")
  split("daily_ohlcv investor_trend short_sale_domestic", TABLES, " ")
  split("일치 불일치 제외 보류", CLASSES, " ")
  E4B = "원인 미확정(E4-b: 09-14 이전에도 어긋난 종목)"
  WINDOW = "누적 조회 창 재현 불가(거래일 당일에 삽입되지 않은 행)"
  print "interval", "stock_id", "symbol", "trade_date", "table", "class", "reason", "changed", "held" > PAIRS
}
function isnum(v) { return v ~ /^-?[0-9]+(\.[0-9]+)?$/ }
function norm(v) {
  v = v ""
  if (v ~ /^-?[0-9]+\.[0-9]+$/) { sub(/0+$/, "", v); sub(/\.$/, "", v) }
  if (v == "-0") v = "0"
  return v
}
function same(a, b) { return norm(a) == norm(b) }
# 투자자 금액: KIS 백만원 -> DB 원. 큰 수의 연산 오차를 피하려고 문자열로 붙인다
function won(m) { if (m ~ /^-?0+$/) return "0"; return m "000000" }
# ROUND(qty / volume * 100, 2), 반올림은 0에서 먼 쪽(MySQL·수집기 HALF_UP과 같음)
function rate(q, v,    n, whole) {
  n = int((q * 20000 + v) / (2 * v)); whole = int(n / 100)
  return norm(sprintf("%.0f.%02.0f", whole, n - whole * 100))
}
function reset() { st = ""; wh = ""; cols = ""; held = ""; why = "" }
function change(col, value, old) {
  st = st col " = " value ", "
  wh = wh " AND " col (old == "NULL" ? " IS NULL" : " = " old)
  cols = cols (cols == "" ? "" : ",") col
}
function hold(col, reason) {
  held = held (held == "" ? "" : ",") col
  if (index(why, reason) == 0) why = why (why == "" ? "" : "; ") reason
}
function emit(t, cls, reason) {
  print IV[date], sid, SYM[sid], date, TABLES[t], cls, reason, cols, held > PAIRS
  count[IV[date], t, cls]++
  classified++
  if (cls == "제외" || cls == "보류") reasons[cls SUBSEP reason]++
}
function finish(t,    cls) {
  if (st != "") {
    cls = "불일치"
    statements[t, ++nstatements[t]] = "UPDATE " TABLES[t] " SET " st "updated_at = NOW() WHERE stock_id = " sid " AND trade_date = '" date "'" wh ";"
    mismatch[IV[date]]++
    if (cols ~ /^short_sell_acc_[a-z_]+(,short_sell_acc_[a-z_]+)*$/) acc_only++
  } else if (held != "") cls = "보류"
  else cls = "일치"
  emit(t, cls, why)
}
src == "days" { if ($4 != "BASE") { D[++nday] = $1; IV[$1] = $4 } next }
src == "stocks" { S[++nstock] = $1; SYM[$1] = $2; next }
src == "dbd" { k = $1 SUBSEP $2; hd[k] = 1; for (i = 1; i <= 6; i++) dbd[k, i] = $(i + 2); next }
src == "dbi" { k = $1 SUBSEP $2; hi[k] = 1; for (i = 1; i <= 8; i++) dbi[k, i] = $(i + 2); next }
src == "dbs" { k = $1 SUBSEP $2; hs[k] = 1; for (i = 1; i <= 8; i++) dbs[k, i] = $(i + 2); created[k] = $11; next }
src == "kd" { k = $1 SUBSEP $2; hkd[k] = 1; for (i = 1; i <= 6; i++) kd[k, i] = $(i + 2); next }
src == "ki" { k = $1 SUBSEP $2; hki[k] = 1; for (i = 1; i <= 8; i++) ki[k, i] = $(i + 2); next }
src == "ks" { k = $1 SUBSEP $2; hks[k] = 1; for (i = 1; i <= 7; i++) ks[k, i] = $(i + 2); next }
src == "flags" { flagged[$1] = 1; flag_line[++nflag] = "- " $2 " (stock_id " $1 "): " $3 " " $4 " DB=" $5 " KIS=" $6; next }
END {
  for (a = 1; a <= nday; a++) for (b = 1; b <= nstock; b++) {
    date = D[a]; sid = S[b]; k = sid SUBSEP date

    # daily_ohlcv
    reset()
    final_volume = (k in hd) ? norm(dbd[k, 5]) : ""
    excluded = ""
    if (!(k in hd)) excluded = "DB 행 없음"
    else if (!(k in hkd)) excluded = "KIS 빈 응답(해당 일자 행 없음)"
    else for (i = 1; i <= 6; i++)
      if (!isnum(kd[k, i]) || (i <= 4 && kd[k, i] + 0 <= 0) || kd[k, i] + 0 < 0) excluded = "KIS 값 검증 실패"
    if (excluded != "") emit(1, "제외", excluded)
    else {
      final_volume = norm(kd[k, 5])
      for (i = 1; i <= 6; i++) if (!same(dbd[k, i], kd[k, i])) change(DC[i], norm(kd[k, i]), dbd[k, i])
      finish(1)
    }

    # investor_trend
    reset()
    excluded = ""
    if (!(k in hi)) excluded = "DB 행 없음"
    else if (!(k in hki)) excluded = "KIS 빈 응답(해당 일자 행 없음)"
    else for (i = 1; i <= 8; i++)
      if (!isnum(ki[k, i]) || (i >= 7 && ki[k, i] + 0 < 0)) excluded = "KIS 값 검증 실패"
    if (excluded != "") emit(2, "제외", excluded)
    else {
      for (i = 1; i <= 8; i++) {
        value = (i >= 4 && i <= 6) ? won(ki[k, i]) : ki[k, i]
        if (same(dbi[k, i], value)) continue
        if (i == 7 && (sid in flagged)) hold(IC[i], E4B)
        else change(IC[i], norm(value), dbi[k, i])
      }
      finish(2)
    }

    # short_sale_domestic (short_sell_acc_qty_rate는 비교·정정 대상이 아니다)
    reset()
    excluded = ""
    if (!(k in hs)) excluded = "DB 행 없음"
    else if (!(k in hks)) excluded = "KIS 빈 응답(해당 일자 행 없음)"
    else {
      for (i = 1; i <= 6; i++) if (!isnum(ks[k, i])) excluded = "KIS 값 검증 실패"
      if (ks[k, 1] + 0 < 0 || ks[k, 2] + 0 < 0 || (ks[k, 7] != "" && !isnum(ks[k, 7]))) excluded = "KIS 값 검증 실패"
    }
    if (excluded != "") emit(3, "제외", excluded)
    else {
      if (!same(dbs[k, 1], ks[k, 1])) change(SC[1], norm(ks[k, 1]), dbs[k, 1])
      if (final_volume == "") hold(SC[2], "공식 분모 없음(daily_ohlcv 행 없음)")
      else if (final_volume + 0 == 0) zero_volume++
      else {
        value = rate(ks[k, 1], final_volume)
        if (value + 0 > 999.9999) hold(SC[2], "비율이 DECIMAL(7,4) 상한 초과")
        else if (!same(dbs[k, 2], value)) { change(SC[2], value, dbs[k, 2]); rate_diff[IV[date]]++ }
      }
      for (i = 3; i <= 4; i++) if (!same(dbs[k, i], ks[k, i - 1])) change(SC[i], norm(ks[k, i - 1]), dbs[k, i])
      for (i = 5; i <= 7; i++) {
        if (same(dbs[k, i], ks[k, i - 1])) continue
        if (created[k] != date) hold(SC[i], WINDOW)
        else change(SC[i], norm(ks[k, i - 1]), dbs[k, i])
      }
      value = ks[k, 7]; old = dbs[k, 8]
      if (value == "") { if (old != "NULL") hold(SC[8], "KIS acml_vol 값 없음") }
      else if (old == "NULL" || !same(old, value)) {
        if (sid in flagged) hold(SC[8], E4B)
        else { change(SC[8], norm(value), old); if (old == "NULL") null_filled++ }
      }
      finish(3)
    }
  }

  printf "--\n-- 대상 문 수: daily_ohlcv %d, investor_trend %d, short_sale_domestic %d\n", nstatements[1], nstatements[2], nstatements[3] > DRAFT
  for (t = 1; t <= 3; t++) for (n = 1; n <= nstatements[t]; n++) print statements[t, n] > DRAFT

  total = nday * nstock * 3
  print "\n## 분류 결과\n"
  print "| 구간 | 테이블 | 일치 | 불일치 | 제외 | 보류 | 합계 |"
  print "|------|--------|------|--------|------|------|------|"
  split("I1 I2", INTERVALS, " ")
  for (v = 1; v <= 2; v++) {
    iv = INTERVALS[v]
    label = (iv == "I1") ? "08-03..08-06" : "09-14..B"
    delete subtotal
    for (t = 1; t <= 3; t++) {
      line = "| " label " | " TABLES[t]; row = 0
      for (c = 1; c <= 4; c++) { n = count[iv, t, CLASSES[c]] + 0; line = line " | " n; row += n; subtotal[c] += n }
      print line " | " row " |"
    }
    line = "| " label " | 구간 소계"; row = 0
    for (c = 1; c <= 4; c++) { line = line " | " (subtotal[c] + 0); row += subtotal[c] }
    print line " | " row " |"
  }
  mismatches = mismatch["I1"] + mismatch["I2"]
  printf "\n- 전체 쌍 수: %d (개장일 %d × 종목 %d × 테이블 3)\n", total, nday, nstock
  printf "- 분류 합계: %d\n- 불일치 합계: %d\n", classified, mismatches
  print "\n## 08-03..08-06 소계 (OD-16 게이트 입력)\n"
  printf "- 08-03..08-06 불일치 쌍 수: %d\n", mismatch["I1"]
  printf "- 08-03..08-06 short_sell_vol_rate 공식값·현재값 차이 건수: %d\n", rate_diff["I1"]
  print "\n## 참고 건수\n"
  printf "- acml_vol이 NULL이라 값을 채우는 행: %d\n", null_filled
  printf "- 누적 컬럼만 불일치한 쌍 수: %d\n", acc_only
  printf "- 거래량 0이라 공식 비교를 건너뛴 쌍 수: %d\n", zero_volume
  print "\n## UPDATE 초안 (문 수 = 대상 행 수)\n"
  for (t = 1; t <= 3; t++) printf "- %s: %d\n", TABLES[t], nstatements[t]
  print "\n## 제외·보류 사유별 쌍 수\n"
  any = 0
  for (key in reasons) { split(key, part, SUBSEP); printf "- %s: %s — %d\n", part[1], part[2], reasons[key]; any = 1 }
  if (!any) print "- 없음"
  print "\n## E4-b 기준선 편차 종목 (total_volume·acml_vol 정정 보류)\n"
  if (!nflag) print "- 없음"
  for (n = 1; n <= nflag; n++) print flag_line[n]
  print mismatches > COUNT_FILE
  if (classified != total) exit 3
}
AWK

{
  echo "-- SPEC-COLLECTOR-AFTERMKT-001 UPDATE 초안. 이 파일을 그대로 실행하지 않는다."
  echo "-- 런북 커밋: $COMMIT"
  echo "-- 실행본 SHA-256: $SCRIPT_SHA"
  echo "-- 경계 B: $BOUNDARY / 진단 시작: $STARTED_AT"
  echo "-- T-009 절차: 정적 검사 -> 독립 재검증 -> 드라이런(ROLLBACK, ROW_COUNT 1:1) -> COMMIT"
} >"$WORK/update-draft.sql"

awk -v PAIRS="$WORK/pairs.tsv" -v DRAFT="$WORK/update-draft.sql.body" -v COUNT_FILE="$WORK/mismatch.count" \
  -f "$WORK/classify.awk" \
  src=days "$WORK/days.tsv" src=stocks "$WORK/stocks.tsv" \
  src=dbd "$WORK/db_daily.tsv" src=dbi "$WORK/db_investor.tsv" src=dbs "$WORK/db_short.tsv" \
  src=kd "$WORK/kis_daily.tsv" src=ki "$WORK/kis_investor.tsv" src=ks "$WORK/kis_short.tsv" \
  src=flags "$WORK/flags.tsv" >"$WORK/summary.md" || die "분류 실패(분류 합계가 전체 쌍 수와 다르거나 awk 오류)"
cat "$WORK/update-draft.sql.body" >>"$WORK/update-draft.sql"
awk -F'\t' 'NR == 1 || $6 == "제외" || $6 == "보류" || $9 != ""' "$WORK/pairs.tsv" >"$WORK/excluded-held.tsv"
MISMATCHES="$(cat "$WORK/mismatch.count")"
[[ $MISMATCHES =~ ^[0-9]+$ ]] || die "불일치 합계 계산 실패"

{
  echo "# KRX 애프터마켓 오염 구간 진단 리포트"
  echo
  echo "- SPEC: SPEC-COLLECTOR-AFTERMKT-001 (T-007)"
  echo "- 런북 커밋: $COMMIT"
  echo "- 실행본 SHA-256: $SCRIPT_SHA"
  echo "- 해시 계산 명령: $SHA_COMMAND"
  echo "- 경계 B: $BOUNDARY"
  echo "- 실행 시각: $STARTED_AT"
  echo "- 구간: [2026-08-03, 2026-08-06] ∪ [2026-09-14, $BOUNDARY]"
  echo "- 비교 기준: KIS J, 일봉 원주가(FID_ORG_ADJ_PRC=1)"
  echo "- 투자자 금액 3컬럼: KIS 백만원 값에 1,000,000을 곱해 원 단위로 비교"
  echo "- short_sell_vol_rate: ROUND(short_sell_qty / daily_ohlcv.volume × 100, 2)"
  echo "- 공매도 누적 3컬럼: 조회창 [D-14일, D]. 거래일 당일에 삽입된 행만 UPDATE 초안 대상"
  echo "- E4-b 기준선 창: 2026-08-07 ~ 2026-09-11"
  echo "- 08-03..08-06 표본 재검증(spec.md E10) 사본: .moai/reports/aftermkt-001/evidence/reverify-*"
  echo
  echo "## 배포 창 점검 (D-OD-19)"
  echo
  echo "- $DEPLOY_NOTE"
  cat "$WORK/summary.md"
} >"$WORK/report.md"

# ---------------------------------------------------------------------------
# 5. 산출물 공개 — 여기까지 성공해야 파일이 남는다
# ---------------------------------------------------------------------------
rm -f "$WORK/resp.json" "$WORK/classify.awk" "$WORK/chunks.tsv" "$WORK/need.tsv" "$WORK/candidates.tsv" \
  "$WORK/base_db.tsv" "$WORK/base_kis.tsv" "$WORK/summary.md" "$WORK/update-draft.sql.body" \
  "$WORK/mismatch.count" "$WORK/deploy.tsv"
[ -f "$WORK/update-draft.sql" ] || die "UPDATE 초안 생성 실패"
FINAL="$OUT/run-$(TZ=Asia/Seoul date +%Y%m%d-%H%M%S)"
[ ! -e "$FINAL" ] || die "출력 경로가 이미 있음: $FINAL"
mv "$WORK" "$FINAL"
DONE=1
echo "진단 완료: $FINAL/report.md (불일치 $MISMATCHES)"
if [ "$MISMATCHES" -gt 0 ]; then exit 1; fi
exit 0
```

## 9. 판정 규칙

(종목, 개장일, 테이블)마다 하나로 분류합니다. 네 분류의 합은 전체 쌍 수와 같아야 하며, 다르면 실행 오류입니다.

| 분류 | 조건 | UPDATE 초안 |
|------|------|-------------|
| 일치 | 비교한 컬럼이 모두 같음 | 없음 |
| 불일치 | 정정할 컬럼이 하나 이상 있음(같은 쌍에 보류 컬럼이 있을 수 있음 — `held` 열) | 해당 컬럼만 |
| 제외 | DB 행 없음, KIS 빈 응답, KIS 값 검증 실패 | 없음 |
| 보류 | 정정할 컬럼은 없고 판단을 미룬 컬럼만 있음 | 없음 |

대상 종목은 `active = 1`이고 `watchlist_removed_at IS NULL`인 국내 `STOCK`·`ETF`·`ETN`·`COMMODITY`입니다. 개장일은 `market_calendar`의 `KRX`를 따릅니다.

보류 사유는 두 갈래이며, **어느 쪽도 사용자 결정 없이 UPDATE를 만들지 않습니다.**

- **원인 미확정(E4-b)**: 09-14 이전(08-07~09-11)에도 `total_volume` 또는 `acml_vol`이 어긋난 종목의 해당 두 컬럼(REQ-AMK-012(d)).
- **누적 조회 창 재현 불가**: `short_sell_acc_qty`·`short_sell_acc_amt`·`short_sell_acc_amt_rate`는 KIS가 **조회 시작일부터** 더한 값입니다. 수집기는 거래일 당일에 [D-14일, D]로 조회하므로 당일 삽입 행은 같은 창으로 재현됩니다. 당일이 아닌 때 삽입된 행(백필 등)은 어떤 창이었는지 알 수 없어, 값이 다르면 보류합니다. 이 세 컬럼은 UPDATE 초안을 만들지 않습니다(REQ-AMK-012(e), D-OD-31).

## 10. 결과 전달

결과를 로컬 `.moai/reports/aftermkt-001/`로 가져옵니다.

```bash
ssh nas-ugreen 'tar -C ~/aftermkt-diag/out -cf - run-여기에_시각' | tar -xf - -C .moai/reports/aftermkt-001/
```

- **OD-16 게이트**: `report.md`의 "08-03..08-06 소계"와 분류 합계를 사용자에게 본문으로 먼저 보고한 뒤, 구간 전체 정정을 유지할지 묻습니다.
- **T-009**: `update-draft.sql`은 정적 검사 → 독립 재검증 → 드라이런 순서로 넘깁니다. 초안은 `daily_ohlcv` → `investor_trend` → `short_sale_domestic` 순서이며, 한 트랜잭션 안에서 실행해야 `short_sell_vol_rate`가 정정된 거래량과 맞습니다.
- **T-009 감사 기록(AC-011(8))**: 런북 경로와 커밋 해시, NAS 실행본의 해시 명령과 출력, 로컬에서 다시 뽑은 블록의 해시, 3절의 `git` 출력과 시각.
- **T-010**: 같은 실행본(해시 동일)으로 다시 실행해 불일치 0을 확인합니다.

정적 검사(AC-011(1)(2))는 초안 파일 경로를 인자로 받습니다.

```bash static-check
f="$1"
echo "DELETE 문: $(grep -ci '^[[:space:]]*delete' "$f" || true)"
awk '/^[[:space:]]*UPDATE /{
  n++
  split($0, part, " WHERE ")
  assign = part[1]; sub(/^.* SET /, "", assign)
  where = " AND " part[2]
  ok = index(where, " AND stock_id = ") && index(where, " AND trade_date = ") && index(assign, "updated_at = NOW()")
  m = split(assign, a, ", ")
  for (i = 1; i <= m; i++) {
    split(a[i], kv, " = ")
    if (kv[1] == "updated_at") continue
    if (!index(where, " AND " kv[1] " = ") && !index(where, " AND " kv[1] " IS NULL")) ok = 0
  }
  if (ok) good++
}
END { printf "UPDATE 문: %d, 조건 충족: %d\n", n, good }' "$f"
```

## 11. 정리

```bash
rm -f "$HOME/aftermkt-diag/db.cnf"
[ -n "${DIAG_MYSQL_CONTAINER:-}" ] && docker exec "$DIAG_MYSQL_CONTAINER" rm -f /tmp/aftermkt-diag.cnf
unset KIS_ACCT_ISA_APP_KEY KIS_ACCT_ISA_APP_SECRET
```

출력 디렉터리에는 비밀값이 없지만 실데이터가 있으므로, 로컬로 가져온 뒤 NAS 사본을 남길지 판단합니다.

## 12. 알려진 한계

- 스크립트는 저장소에 파일로 커밋하지 않으며 단위 테스트가 없습니다(D-OD-22). 논리 오류가 초안과 재진단에 같은 방향으로 들어가면 재실행 불일치 0이 잡지 못하므로, T-009의 독립 재검증을 생략하지 않습니다.
- 비교 기준은 실행 시점의 KIS 응답입니다. 분할·병합이 있었던 종목은 `acml_vol`(수정주가 기준)이 과거값까지 바뀔 수 있습니다.
- E4-b 기준선은 09-14 이전 전 기간이 아니라 08-07~09-11 표본입니다.
- KIS가 특정 종목에 계속 `rt_cd` 오류를 돌려주면 진단 전체가 실행 오류로 끝납니다. 이때는 원인을 확인한 뒤 런북을 고쳐 새 커밋으로 진행합니다.
