# Changelog

이 프로젝트의 주요 변경사항을 기록한다. 형식은 [Keep a Changelog](https://keepachangelog.com/ko/1.1.0/)를 따른다.

## [Unreleased]

### Security

- NAS self-hosted 러너에서 실행되는 action의 Dependabot 갱신 PR은 자동 병합하지 않고 사람 검토로 돌림 (`.github/workflows/dependabot-auto-merge.yml`, `.github/scripts/selfhosted-actions.sh`, SPEC-INFRA-CVE-SCAN-005 REQ-CVE-017)
  - 배경 — NAS 러너 사용자는 `docker` 그룹 소속이라 호스트 root와 같은 권한을 가진다. 지금까지는 메이저가 아닌 action 갱신이 사람 검토 없이 main에 들어가 다음 실행에서 그대로 NAS에서 돌았다
  - 새 `decide` job이 판정 시점의 base 브랜치 워크플로 파일에서 "GitHub-hosted 레이블 리터럴로만 지정되지 않은 job"이 쓰는 action 집합을 파생하고, PR diff의 `uses:` 변경 줄과 대조한다. 겹치면 auto-merge를 걸지 않고, 이미 켜져 있으면 해제를 시도하며, 사유 코멘트를 단다. 해제·코멘트가 실패하면 PR에 실패 체크로 드러난다
  - 판정 job에는 `uses:`·`container:`·`services:`가 없고 입력은 전부 `gh api`로 읽는다 — 검토 대상 PR이 바꾼 action 코드가 판정보다 먼저 돌지 않는다. 판정 규칙(스크립트)도 PR이 아니라 base 브랜치에서 받는다
  - 판정 불가 입력(파일 조회·해석 실패, patch 생략, 재사용 워크플로 호출 등)과 자동 병합 워크플로 자체를 바꾸는 PR도 사람 검토로 보낸다(fail-closed). 그래서 `actions/checkout`(hosted job도 씀)과 `dependabot/fetch-metadata`·`actions/create-github-app-token` 갱신 PR은 앞으로 항상 사람 검토다
  - 기존 `auto-merge` job은 스텝을 바꾸지 않고 `needs: decide`와 판정 조건만 더했다. 같은 PR의 겹친 실행은 최신 실행만 남긴다(워크플로 `concurrency`), fork에서 온 PR은 판정·병합 모두 건너뛴다
  - 한계 — 이미 켜진 auto-merge를 끄는 장치는 해제 시도 하나뿐이고 main의 필수 체크는 `status-check` 하나라, 해제가 권한 부족으로 실패하거나 `status-check` 통과보다 늦으면 병합될 수 있다. 사람 검토 판정이 난 PR은 운영자가 auto-merge 상태를 확인한다

### Changed

- 주간 CVE 스캔에서 DB 이미지(`mysql`·`redis`)를 월간 보고로 분리하고, DB 이미지의 CISA KEV 등재 취약점은 주간 알림으로 알림 (`.github/workflows/cve-scan.yml`, `.github/scripts/cve-scan-targets.sh`, SPEC-INFRA-CVE-SCAN-006)
  - 배경 — DB 이미지는 CD가 재시작하지 않아 조치가 수동이다. 매주 같은 수치와 "새 빌드 있음"이 반복돼 서드파티 알림의 신호를 흐렸다
  - 이미지를 그룹으로 나눈다 — 그룹 A는 정규화한 저장소가 `mysql`·`redis`인 이미지(스크립트의 `CST_GROUP_A_REPOS` 한 줄), 그룹 B는 나머지 서드파티 이미지. 그룹 B와 self-built·예외 만료의 주간 알림 내용은 그대로다. 스캔 주기(cron `0 8 * * 1`)도 그대로다
  - 그룹 A의 수치·새 빌드·스캔 기준은 주간 알림에서 빠지고, 그 달 마지막 일요일(KST)을 기준으로 한 별도 메시지 `🗄️ aaa-infra DB 이미지 월간 보고`로 나간다. 기준 일요일 뒤 처음 도는 주간 실행이 보내며 실행 요일에는 의존하지 않는다. 기준 일요일보다 7일 이상 뒤에 나가면 `(지연 발송 …)`을 붙인다
  - 중복 발송은 발송 기록 아티팩트 `cve-group-a-report-YYYY-MM`(보존 62일)으로 막는다. 기록을 읽지 못하면 보내고 "중복일 수 있음"을 표시한다. 수동 실행에 `group_a_report` 입력(`auto` 기본·`send`·`skip`)을 추가했다 — `send`는 기록을 읽지도 남기지도 않고 보내며 `skip`은 보내지 않는다
  - 그룹 A를 심각도 필터 없이 스캔해 전 심각도를 CISA KEV 카탈로그(기본 출처 → 미러)와 대조한다. 등재된 취약점은 주간 알림 맨 위 `[DB 이미지 — 즉시 확인]` 블록에 나가고, 승인·미만료 예외와 일치해도 `예외 적용 중`을 붙여 싣는다. CRITICAL/HIGH 수치는 예전과 같은 기준으로 센다
  - 카탈로그를 받지 못하거나 스캔 결과를 대조하지 못하면 `[KEV 확인 불가]`, 그룹 A 이미지를 실행본으로 대조하지 못하면 `[KEV 대조 미흡]`으로 드러내며, 이 경우에도 주간 알림이 나간다. 주간 알림이 다른 사유로 나가는 주에 그룹 A에 문제가 없으면 `KEV 해당 없음(카탈로그 …)` 한 줄만 붙는다
  - 한계 — 일일 KEV 점검은 두지 않았다. KEV 등재를 다음 주간 실행에서 알게 되고, 예약 실행이 늦게 시작되는 점(2026-12-14 예정분이 20시간 20분 지연)까지 합쳐 최악 약 8일 늦다. 일치는 Trivy가 CVE ID로 보고한 취약점에 한한다
  - 직전 항목(SPEC-INFRA-CVE-SCAN-005)의 "새 빌드 있음·compose 미적용·비교 불가는 0건이어도 알림" 설명은 그룹 B에만 해당한다. 그룹 A의 같은 정보는 월간 보고로 간다

- 주간 CVE 스캔이 서드파티 이미지를 compose 태그가 아니라 NAS에서 실제로 실행 중인 이미지의 digest로 스캔 (`.github/workflows/cve-scan.yml`, `.github/scripts/cve-scan-targets.sh`, SPEC-INFRA-CVE-SCAN-005)
  - 배경 — 같은 태그로 재빌드되는 이미지(`mysql:8.4`·`redis:8.12` 등)는 레지스트리 내용이 바뀌어도 NAS 컨테이너는 그대로라, 주간 알림이 NAS가 돌리지도 않는 이미지의 수치를 보고해 왔다(2026-12-08 실측: mysql 알림 HIGH 33, 실행본 HIGH 155)
  - 새 `inspect-running` job(NAS self-hosted, 예약·수동 실행만)이 compose가 지정한 컨테이너의 실행 상태·생성 시 참조·레지스트리 digest만 `docker inspect`로 읽어 아티팩트(보존 1일)로 넘긴다. NAS에서 pull·재시작·재생성은 하지 않는다
  - `scan-thirdparty`는 수집 job을 최대 20분 기다린 뒤, 이미지마다 실행본 digest를 스캔한다. 러너 무응답·컨테이너 없음·digest 없음 등으로 실행본을 확인하지 못한 이미지는 지금처럼 레지스트리 최신본을 스캔하고 사유를 남긴다
  - 실행본과 레지스트리 최신본을 linux/amd64 이미지 기준으로 비교한다(다른 아키텍처만 재빌드된 경우는 같은 이미지로 본다)
  - 실행본을 스캔하므로 첫 실행부터 일부 이미지의 HIGH 수치가 크게 늘 수 있다 — 새 취약점이 아니라 지금까지 가려져 있던 실제 상태다
  - 알림의 서드파티 이미지 줄마다 무엇을 스캔했는지 표기한다 — `실행본 {digest 8자} (빌드 날짜)` 또는 `[실행본 확인 불가] 레지스트리 최신본`(사유 포함, 모든 이미지가 같은 사유면 섹션 맨 위에 한 번). 레지스트리에 다른 빌드가 있으면 `새 빌드 있음`, compose 변경이 아직 반영되지 않았으면 `compose 미적용(실행 … / compose …)`, 레지스트리 조회에 실패하면 `[비교 불가]`를 덧붙인다
  - 새 빌드 있음·compose 미적용·비교 불가·실행본 확인 불가는 CRITICAL/HIGH가 0건이어도 알림을 보낸다(운영자에게 새 빌드를 알리는 경로가 이 알림뿐이다). 업그레이드하지 않는 동안 "새 빌드 있음"은 매주 반복된다
  - 서드파티 섹션은 2,500자를 넘지 않게 이미지 줄을 뒤에서부터 줄이고 생략 건수를 적는다. 이미지별 상세 표는 실행 기록의 `scan-resolution` 아티팩트(보존 1일)에 있다
  - 러너가 응답하지 않는 주에도 알림은 "실행본 확인 불가" 표기와 함께 나간다. 두 스캔과 알림이 모두 성공한 뒤에도 수집 job이 대기열에 남아 있으면 새 `reap-pending-inspect` job이 실행을 취소해 24시간 매달리지 않게 한다(이때 실행 결론은 `cancelled`). 앞 단계가 실패한 실행은 취소하지 않아 `failure`가 그대로 남는다 — 단 수집 job이 대기열에 남은 경우 그 표시는 최대 24시간 늦게 나타난다
  - 수동 실행에 `simulate_runner_down` 옵션(기본 꺼짐)을 추가했다. 켜면 수집 job을 러너 없는 라벨로 보내 러너 무응답 경로를 실제 러너에 영향 없이 재현한다(약 20분 소요)

### Fixed

- `AnalyzerTrainingWeeklySilent`가 analyzer 재시작 뒤 정상 주간 학습을 무음 실패로 오판하던 문제 (`config/vmalert/rules.yml`, aaa-infra#229)
  - 배경 — 재시작하면 multiprocess 카운터가 지워지고 다음 주간 실행이 같은 값으로 되돌려 놓아(5 → 공백 → 5), 8일 증가량이 0으로 읽혔다
  - 판정 신호를 카운터 증가량에서 시장별 마지막 완료 시각 게이지(`aaa_analyzer_training_run_last_completed_timestamp_seconds`)의 경과 시간(8일 초과) 또는 30일 부재로 바꿨다. 월간 실행(`market="all"`)은 제외한다
  - 이 게이지를 내보내는 analyzer 버전이 필요하다. 게이지의 첫 값이 생기기 전(다음 주간 학습 완료 전)에는 부재 조건으로 알림이 발화한다

- cadvisor 이미지를 `gcr.io/cadvisor/cadvisor:v0.55.1` → `ghcr.io/google/cadvisor:v0.61.1`로 전환 (`docker-compose.yml`)
  - 배경 — 상류가 v0.56.0부터 ghcr.io에만 게시해 gcr.io 경로는 v0.55.1에서 멈췄고, dependabot이 새 버전을 찾지 못한 채 주간 CVE 스캔에 CRITICAL 4·HIGH 91이 보고됐다(2026-12-08). v0.61.1은 같은 조건에서 CRITICAL 0·HIGH 17
  - 검증 — NAS에서 별도 이름의 프로브 컨테이너(동일 마운트·보안 옵션)로 aaa-* 13개 컨테이너 식별·healthcheck 정상 확인. 메모리 추이는 수 분 관찰뿐이라 미확인(v0.57.0·v0.60.0에서 cgroup v2 지표가 추가되어 지표 수 약 12% 증가)
- VictoriaMetrics·vmalert v1.147.0 → v1.158.0 상향 + vmalert unittest 기준 시각 정합 (`docker-compose.yml`, `config/vmalert/rules_test_*.yaml`, `.github/dependabot.yml`, 관련: aaa-infra#139)
  - #139 원인 정정 — v1.148.0부터의 unittest 실패는 "time()이 호스트 벽시계로 바뀐 회귀"가 아니라 vmalert-tool unittest 기본 시작 시각이 1970-01-01에서 2000-01-01로 바뀐 의도된 변경이다(v1.148.0 Update Note 1, 업스트림 #11219/#11437). 기존 테스트는 `time() == eval_time`(기준 0)을 전제로 작성되어 있었다
  - 테스트 이관 — v1.158.0에서 추가된 테스트 그룹별 `start_timestamp`(업스트림 #11807)를 `86400`(1970-01-02, VM 스토리지가 1970-01-01을 예약하므로 허용 최솟값)으로 지정해 `time() = 86400 + eval_time`으로 고정. time()을 쓰는 룰을 검증하는 그룹에만 적용하고, 절대 시각인 시리즈(last_load·expected_run·gate last_update·tick last_seen·backup last_success·analyzer last_cycle)만 86400만큼 밀었다. 기간·개수 값(run_margin 등)과 boot-unset 센티널 0은 그대로 둔다. 룰(`rules.yml`)과 기대값은 변경 없음
  - 이관 전 v1.158.0에서는 12개 샤드 중 6개(core·gap_daily·watermark_slow·websocket·backup·analyzer_inference)가 실패했고, 통과하던 발화 케이스 일부(core_slow T8, gap_weekly T23/T24 등)도 기준 시각이 약 30년 뒤라 임계와 무관하게 발화하고 있었다. 이관 후 로컬 `run-unittests.sh` 12개 샤드 전부 통과
  - v1.158.0은 일별 인덱스만 기록한다(v1.158.0 Update Note 3, 업스트림 #11196) — 같은 데이터 디렉터리로 이전 버전에 되돌리면 상향 이후 적재분을 조회할 수 없고, `-disablePerDayIndex`도 추가하면 안 된다(compose 주석에 기록)
  - 업스트림 릴리스 노트상 보안 수정(Go·Alpine 베이스 갱신, vmui XSS 수정, native import 수정)이 포함된다. 로컬에서 이미지 베이스가 Alpine 3.25이고 healthcheck용 `wget`이 있음을 확인
  - `.github/dependabot.yml`의 VM·vmalert `ignore` 2건(#139 고정용)을 제거해 자동 범프를 다시 받는다
- cadvisor 컨테이너 메모리 한도 256M → 512M 상향 (`docker-compose.yml`, `docs/TECHSPEC.md` 메모리 예산 표 합계 5,136MB로 재산정)
  - 2026-11-11 06:25~08:31 KST에 OOM kill 7회 발생, 직전 최소 48시간 working set이 한도(256MiB)에 근접(약 250~255MiB). 한도 상향만 한 조치이며 메모리 증가 원인(호스트 systemd cgroup 추적 등)은 별도 조사 대상
- VictoriaLogs distroless 이미지 전환으로 실행 불가해진 healthcheck 제거 + vmalert 외부 생존 감시로 대체 (SPEC-OBSV-VLOGS-HEALTH-001, REQ-VLH-001~008)
  - 배경 — dependabot이 `victoriametrics/victoria-logs`를 v1.51.0 → v1.52.0으로 올리면서(2026-07-17) 이미지가 Alpine에서 distroless로 바뀌어 셸·`wget`이 사라졌다. compose의 `wget` 기반 healthcheck가 실행 불가해져 컨테이너가 `unhealthy`로 판정되고, `depends_on: service_healthy`로 묶인 `vector`가 Created에 멈춰 로그 파이프라인이 중단됐다. 즉시 조치는 v1.51.0 롤백(53e0a84), 이번 SPEC이 근본 수정
  - `docker-compose.yml` — `victorialogs` 서비스의 `healthcheck:` 블록 제거, `vector`의 `depends_on.victorialogs.condition`을 `service_healthy` → `service_started`로 변경(432c24b)
  - `config/victoriametrics/scrape.yml` — `job_name: victorialogs`(대상 `aaa-victorialogs:9428`) scrape job 등록(82b27cc)
  - `config/vmalert/rules.yml` — `victorialogs-liveness` 그룹에 `VictorialogsDown` 알람 추가(`up{job="victorialogs"} == 0`, `for: 90s`, `severity=critical`·`component=victorialogs`·`tier=TICKET`), `config/vmalert/rules_test_ops.yaml`에 단위 테스트 2건(지속 다운 시 발화, 정상 시 무발화) 추가(f377d74)
  - 이미지는 이후 dependabot이 v1.53.0으로 올렸다(85d36da, 2026-10-05). SPEC의 이미지 재상향 태스크(T6)는 생략되어 이 SPEC에 귀속되는 compose 이미지 변경은 없다
  - sync 전 로컬 점검 — `config/vmalert/check-alert-coverage.sh` exit 0(룰 61개, 허용목록 미커버 2개, 끊긴 참조 0개), vmalert-tool v1.147.0 `rules_test_ops.yaml` unittest SUCCESS
  - 라이브 실측(NAS, 2026-11-03 KST) — `aaa-victorialogs` v1.53.0·Up 11일·재시작 0회·healthcheck 없음, `aaa-vector` 가동 중, `up{job="victorialogs"}` = 1(직전 11일 최솟값 1), vmalert에 `VictorialogsDown` 룰 로드 확인. 통제 정지 테스트: 10:47:42에 `docker stop aaa-victorialogs` → +75초 `pending` → +165초 `up=0` 및 `ALERTS{alertname="VictorialogsDown",alertstate="firing",severity="critical",tier="TICKET"}` → 재기동 후 `up=1`, 약 3분 내 해소(VictoriaLogs 스토리지 오픈 약 26초). 테스트 내내 `aaa-vector` 가동 유지
  - 후속 확인(2026-11-03) — (1) `tier=TICKET` 알람의 수신 채널 도달: 정지 테스트 중 텔레그램에 `[점검]`이 10:50, `[해소]`가 10:55 KST에 수신됨(운영자 확인). 라우트는 `tier = "TICKET"` → `system-bot-telegram-ticket`(`send_resolved: true`)이며, 알람매니저 텔레그램 카운터는 14:54 KST 재시작(v0.34.2)으로 초기화되어 증거로 쓰지 않음. (2) healthcheck 없는 컨테이너의 `docker compose up --wait`(DP-2): `reflect.sh`와 같은 형태(`up -d --wait --wait-timeout 60 --no-deps`)를 헬스체크 없는 `alpine:3` 컨테이너에 로컬 실행해 종료코드 0·1초·`running` 확인(NAS 실제 victoria-logs 이미지로 시험한 것은 아님). (3) CI: 7월 구현 커밋별 run은 조회되지 않았고(원인 미규명), 현재 main 내용 기준으로는 PR #199의 8개 체크가 모두 통과
- notifier 서비스에 `.env.notifier` env_file 배선 추가 (SPEC-NOTIFIER-FILTER-001)
  - `docker-compose.yml` — `notifier` 서비스 `env_file`에 `${AAA_SSD_BASE}/secrets/.env.notifier`를 `.env.common` 다음으로 추가. aaa-notifier가 SPEC-NOTIFIER-FILTER-001부터 `MYSQL_NOTIFIER_PASSWORD`로 DB에 접속하므로(장전 참조 SELECT + `notification_log` DRYRUN INSERT), 배선 없이 배포하면 환경변수 미해석으로 기동에 실패한다. 위 SPEC-NOTIFIER-SCHEMA-001 항목에서 이연해 둔 DB 접속 배선을 여기서 마무리
  - 시크릿 파일 `secrets/.env.notifier`는 SCHEMA-001 작업 당시(2026-09-18) NAS에 이미 준비됨 — 이번 변경은 compose 배선만 추가. `TELEGRAM_TRADE_BOT_TOKEN`은 파일에 있으나 TELEGRAM-001 전까지 앱이 참조하지 않는다(주석 갱신)
  - aaa-notifier FILTER-001 이미지 배포보다 먼저 반영되어야 한다

### Added

- analyzer 학습 결과 회수·재시도를 위한 인프라 (SPEC-ANALYZER-TRAIN-RECOVERY-001, PR #227·#228)
  - 실행 기록 쓰기 볼륨 `${AAA_SSD_BASE}/data/analyzer` → 컨테이너 `/var/lib/aaa-analyzer`, `TRAIN_AUTOMATION_RUN_RECORD_DIR` 주입 (`docker-compose.yml`)
  - `scripts/init-nas.sh`의 디렉터리 생성(1005:1005, 750)과 `--reset-acl` 대상에 추가, `docs/UGOS-ACL-RESET.md` 갱신
  - 알림 `AnalyzerTrainingRecovered` 신설 — 회수·재시도를 거쳐 최종 성공한 실행을 알린다. 기존 학습 알림 규칙의 식은 바꾸지 않았다
  - 2026-12-11 NAS에 compose를 수동 반영했고 볼륨이 쓰기 가능으로 마운트됨을 확인했다. NAS의 `getfacl`과 `--reset-acl` 뒤 기록 읽기·갱신은 확인하지 않았다

- notifier MySQL 계정/grant 스캐폴딩 + TECHSPEC §4 출처 정정 (SPEC-NOTIFIER-SCHEMA-001, REQ-NOTIFIER-SCHEMA-021~025/031)
  - `config/mysql/initdb.d/04-init-notifier.sh` 신설 — fresh-init 시 `notifier`@`%` 계정을 `CREATE USER IF NOT EXISTS` + `GRANT SELECT ON aaa.*`로 생성(`01-init-collector.sh`/`02-init-analyzer.sh`/`03-init-backup.sh` 다음 lexical 순번)
  - `config/mysql/grants/notifier-grants.sql` 신설 — `analyzer-grants.sql` 패턴을 미러링, `GRANT INSERT ON aaa.notification_log`만 부여(UPDATE/DELETE/DDL 권한 없음 — INSERT-ONLY를 DB 권한 수준으로 강제). aaa-collector의 `notification_log` 마이그레이션(V49) 배포 확인 이후에만 적용 가능(MySQL 8.4는 존재하지 않는 테이블에 대한 테이블 단위 GRANT를 ERROR 1146으로 거부)
  - `.env.example`의 예약 주석 라인(`# MYSQL_NOTIFIER_PASSWORD=...`) 주석 해제
  - `docs/TECHSPEC.md` §4 정정 — `notification_log`를 "테이블명 + 주요 컬럼 윤곽만 정의" 서술에서 제외, DDL 상세 출처를 SPEC-NOTIFIER-SCHEMA-001 및 Flyway `V49__notifier_create_notification_log.sql`로 명시(`order_log`는 그대로 outline-only로 남음)
  - `aaa-notifier` 빌드·`docker-compose.yml` notifier 서비스 블록에는 DB 접속 배선을 추가하지 않음(TELEGRAM-001/FILTER-001로 이연, REQ-NOTIFIER-SCHEMA-041)
  - 라이브 NAS 확인 완료(2026-09-29): `SHOW GRANTS FOR 'notifier'@'%'`가 `USAGE ON *.*` + `SELECT ON aaa.*` + `INSERT ON aaa.notification_log` 정확히 3건, UPDATE/DELETE/DDL 권한 없음 확인

### Added

- 인프라 컨테이너 7종 로그 영속화 — Docker `journald` 드라이버 + Vector `journald` source (SPEC-OBSV-LOGS-004, AC-001~AC-016 전건 PASS)
  - `docker-compose.yml` — `victoriametrics`/`vmalert`/`alertmanager`/`victorialogs`/`vector`/`node-exporter`/`cadvisor` 7개 서비스의 `logging` 드라이버를 `json-file`(`*default-logging`)에서 `journald`로 개별 전환. 나머지 5개 서비스(`mysql`/`redis`/`collector`/`analyzer`/`notifier`)는 기존 `x-logging: &default-logging` 앵커 참조 불변. `vector` 서비스에 `group_add: "999"`(systemd-journal, 기존 `"1005"` 유지) + `/var/log/journal`·`/run/log/journal`·`/etc/machine-id` 3개 읽기 전용(`:ro`) 마운트 추가 — 기존 하드닝(`user`, `cap_drop`, `read_only`, `tmpfs`)은 불변
  - `config/vector/vector.yaml` — `type: journald` source(`infra_journal`) 신설, `include_matches.CONTAINER_NAME`에 **정확히 6개**(`aaa-victoriametrics`/`aaa-vmalert`/`aaa-alertmanager`/`aaa-victorialogs`/`aaa-node-exporter`/`aaa-cadvisor`)만 지정 — `aaa-vector`는 의도적으로 제외(드라이버 전환 7개 ≠ 저널 수집 6개 비대칭, 자기증폭 루프 방지). Vector 자가 관측용 `type: internal_logs` source(`vector_internal`)를 별도 독립 transform으로 배선(부분 롤백 가능성 확보). `PRIORITY`→`log.level` coarse 매핑(stdout/stderr 구분이며 바이너리 자체 로그 레벨 아님, 한계는 주석에 명시), 기존 `collector_logs`/`analyzer_logs`/`parse_ecs`/`parse_analyzer`는 무변경 — 신규 경로만 `sinks.victorialogs.inputs`에 추가 배선
  - `docs/JOURNALD-RETENTION.md` 신규 — `/etc/systemd/journald.conf`의 `SystemMaxUse`(호스트 레벨, 이 레포 IaC 관리 밖) `50M`→`512M` 수동 상향 절차 + 적용 확인(`systemd-analyze cat-config`) + 보존 윈도우 재확인 + 60분 미만 시 재-에스컬레이션 기준 문서화
  - 배포 후 라이브 실측(NAS, 2026-09-29): `docker logs` 7개 전건 정상, VictoriaLogs `service.name`별 6개 값 각 ≥1건 적재 확인, vector 자가 관측 41건(배포 직후 1회성 연결거부 버스트, 증폭 패턴 없음), vector 자원 사용 MEM 62.93%(80.55MiB/128MiB)·CPU 0.78%(상한 대비 여유), 실효 저널 보존 창 81분(60분 임계 상회, 재상향 불필요)
- CD `OBSERVED_SERVICES` 화이트리스트에 cadvisor 누락 보완 (`.github/deploy/reflect.sh`) — SPEC-OBSV-LOGS-004 M4-fix. `docker-compose.yml`의 cadvisor `journald` 전환 diff가 CD `up` 대상에서 누락되던 결함 수정. `reflect_test.sh`에 cadvisor 전용 회귀 테스트 추가

### Fixed

- CD 반영 판정의 compose 서비스 블록 경계 정규식 mawk 이식성 결함 수정 (SPEC-INFRA-CICD-003, 관련: aaa-infra#178)
  - `.github/deploy/reflect.sh` — 형제 서비스 경계 정규식이 구간표현식(`\{…\}`)에 의존해, NAS 러너 기본 awk인 mawk 1.3.4에서 매치가 0건이 되고 마지막 서비스(alertmanager) 변경이 전체 서비스 변경으로 오판되던 문제를 수정. 구간표현식 없는 `^  [A-Za-z0-9_-][A-Za-z0-9_-]*:` 형태로 바꿔 mawk 2종·gawk·BSD awk·busybox awk 5개 구현에서 동일하게 동작함을 확인
  - `.github/deploy/reflect_test.sh` — 마지막 서비스 변경 시 `UP:alertmanager`만 산출하는지 검증하는 회귀 테스트 추가(18 → 19개)
  - `.github/workflows/ci.yml` — `deploy-reflect-test` job 신설. PATH shim으로 mawk를 강제해 `reflect_test.sh`를 실행하고 `status-check` 의존에 추가 — PR #179 CI에서 통과 확인
  - 라이브 확인(2026-09-25): 병합 후 CD Deploy run 36109975366에서 판정이 기존의 `NOTIFY:…수동 검토 필요`가 아닌 `UP:alertmanager`로 나왔고 `aaa-alertmanager` 컨테이너만 재생성됨. NAS `docker inspect` 결과 `prom/alertmanager:v0.34.1`로 running 상태이며, 다른 서비스는 재시작되지 않음

### Changed

- `AnalyzerInferenceDeadman` 데드맨 알림 collector 앵커 기반 재설계 + 라우팅 활성화 (SPEC-OBSV-ANALYZER-DEADMAN-001 M3/M4/M6/M7 — 위 SPEC-ANALYZER-INFER-001 M9 항목의 후속)
  - `config/vmalert/rules.yml` — expr을 `absent_over_time(aaa_analyzer_inference_cycle_duration_seconds_count[35m])`(메트릭 부재만으로 판정 — 재기동 직후 거짓 양성 + 정체 시 거짓 음성의 양방향 결함)에서, collector 배치 완료 시각(`aaa_collector_batch_last_load_seconds`) 대비 analyzer 마지막 사이클 시각(`aaa_analyzer_inference_last_cycle_seconds`)의 지연 비교식으로 재설계 — 35분 캐치업 마진 + 60초 드리프트 임계(둘 다 잠정값, 추가 실측 튜닝 대기). `rules_test_analyzer_inference.yaml`을 무발화·진짜정체발화·재기동직후무발화·캐치업무발화 4개 케이스로 재작성
  - `config/alertmanager/alertmanager.yml` — 위 SPEC-ANALYZER-INFER-001 M9에서 선반영해둔 가로채기 route(tier 라우팅보다 먼저 no-op 리시버로 보내던 것)와 `analyzer-inference-deadman-mute` 리시버를 제거해 실제 라우팅 활성화 — `system-bot-telegram-ticket`로 정상 도달 확인(NAS `amtool config routes test` 라이브 검증, 2026-09-25)
  - `rules.yml`/`rules_test_analyzer_inference.yaml`의 "라우팅 비활성"/"발송은 억제" stale 주석을 활성화 상태 서술로 정합화
  - 활성화 전제: aaa-analyzer 측 게이지+Redis 영속화(위 SPEC-ANALYZER-INFER-001 M9 항목의 "알려진 갭")가 main 병합·NAS 배포·3일 관측 후 실측값 정상 기록을 확인(2026-09-25)한 뒤에만 진행 — 순서 보장으로 재설계 전 재기동-소실 결함의 재발을 차단
  - PR #176(`WT-deadman-routing-activate` → main, 병합 커밋 `5a0276e`), CI 7개 체크 전부 통과(`vmalert-unittest`/`compose-config`/`shellcheck`/`vector-validate`/`amtool-check`/`vm-scrape-dryrun`/`status-check`)
- cve-scan.yml의 scan-self-built job이 --ignore-unfixed 적용 + 레포별 .trivyignore 승인·미만료 예외 제외 후 CRITICAL/HIGH 집계 — push-time 블로킹 게이트와 판정 기준 정합(SPEC-INFRA-CVE-SCAN-004 M2), post-exclusion count>0 시 '다음 릴리스 빌드가 이 게이트에 막힙니다' 문구 추가

### Added

- aaa-analyzer 추론 서버 인프라 배선 (SPEC-ANALYZER-INFER-001 M9, REQ-AIF-140/141/142)
  - `docker-compose.yml` — `analyzer` 서비스에 `depends_on.redis: condition: service_healthy` 추가(기존 `mysql` 단독 의존에 추가, collector 서비스와 동일 패턴)
  - Redis ACL 실측(NAS 프로덕션, `appuser` 계정) — `+@all -@dangerous`로 스트림 명령 5종(XADD/XGROUP CREATE/XREADGROUP/XACK/XAUTOCLAIM) 전부 라이브 성공 확인, 신규 계정 발급 불요(기존 `appuser` 재사용 확정)
  - vmalert 신규 그룹 `analyzer-inference-deadman`(알림 `AnalyzerInferenceDeadman`) — `absent_over_time(aaa_analyzer_inference_cycle_duration_seconds_count[35m])`, N=30분(REQ-AIF-142, M7 domestic 실측 745.88초 대비 2.4배 마진) + 전용 unittest 샤드 `rules_test_analyzer_inference.yaml` 신설
  - `alertmanager.yml` — `AnalyzerInferenceDeadman`을 tier 라우팅보다 먼저 가로채 no-op 리시버(`analyzer-inference-deadman-mute`)로 보내는 route 최상단 추가. **라우팅은 의도적으로 비활성화**: aaa-analyzer 측 `__main__.py` 파이프라인 배선이 이 SPEC 범위 밖(후속 미작성 SPEC 소관)으로 남아 `aaa_analyzer_inference_*` 메트릭이 어떤 실행 경로에서도 아직 발행되지 않으므로, 활성 라우팅 배포 시 메트릭 부재로 상시 발화(거짓 양성)한다. 룰·유닛테스트만 선반영하고 활성화 절차는 `aaa/TODO.md`의 "AnalyzerInferenceDeadman" 항목에 기록(후속 파이프라인 배선 SPEC 완료 후 null 라우팅 제거)
  - PRD confidence 표기 정정("0.0~1.0" → DDL 확정값 "0.500~1.000") + TECHSPEC "500MB 예산" 문구를 실측(NAS 프로덕션 peak RSS: domestic 259.39MiB / overseas 272.52MiB, `ru_maxrss` 기준)에 근거해 400MB 확정으로 정정
  - TECHSPEC §6.1(등급 경계) 개정 — INFER-001 M4 실데이터 역산 결과 반영(수치는 코드 산출물에만 존재, 문서에 하드코딩하지 않음), §6.6(가격 밴드 스윕) 개정 — 해외 그리드 범위(±15%→±21.5%)·병합 임계(1% 확정)·가상 일봉 규칙(동결 유지) 실측 결과 반영, PRD §3 등급 확정 지연 목표 `[TBD]분` → 20분 확정(M7 실측 근거)
  - **알려진 갭**: `aaa_analyzer_inference_*` 메트릭명이 aaa-analyzer M8에서 확정된 실제 값과 일치하는지 이 M9 작업에서는 aaa-analyzer 소스 범위 밖이라 재대조하지 못함 — 후속 파이프라인 배선 SPEC이 룰 활성화 전 재확인 필요
- MySQL/Redis 로그 보존 정리 타이머 신설 (SPEC-INFRA-LOG-CLEANUP-001, REQ-LC-*)
  - `scripts/aaa-log-cleanup.sh` — `${AAA_HDD_BASE}/logs/{mysql,redis}` 2개 디렉토리에 대해 mtime 기준 30일(`RETENTION_DAYS`) 초과 파일을 삭제. `aaa-analyzer`/`aaa-collector`/`aaa-notifier`는 이미 활성 확인된 자체 회전(Python 네이티브 / logback rollingpolicy)이 있어 대상에서 제외 (REQ-LC-001~006)
  - `scripts/aaa-log-cleanup.timer`/`.service` — systemd system(root) scope, 매주 일요일 06:30 KST 발화, `aaa-reset-acl.service`와 동일한 `After=local-fs.target storage_serv.service filemgr_serv.service` 체인 사용, 기존 백업 타이머 3종과 OnCalendar 충돌 없음 (REQ-LC-007~009)
  - `docs/TECHSPEC.md` §2.3 갱신 — MySQL/Redis 및 non-Java 서비스에 대한 OS 레벨 30일 보존 정책 명문화, ADR-011의 Java 로테이션 목표와 구분 (REQ-DOC-LC-001)
  - NAS 배포: root-scope 유닛 설치 + `enable --now` 완료, `systemctl list-timers`로 다음 발화 확인 완료(운영자 수동 실행)

### Removed

- 미사용 백업 타이머 self-heal watchdog 제거 (SPEC-INFRA-LOG-CLEANUP-001, REQ-WD-*)
  - `scripts/aaa-timer-watchdog.service`/`.timer`, `scripts/watchdog-restart-timers.sh` 저장소에서 삭제 — 3개 백업 타이머(`aaa-backup-{mysql,binlog,restore-drill}`)가 root(system) scope로 전환되어(`0738f2d`) systemd가 재부팅 후 재무장을 자체 보장하므로, 재부팅 후 재무장 실패에 대응하던 이 watchdog는 더 이상 필요하지 않음 (REQ-WD-001)
  - NAS 라이브 잔존물(user-scope 유닛 파일 + 배포 스크립트 사본) 이중 확인(`systemctl --user list-unit-files` + `~/.config/systemd/user/` 조회) 후 제거 완료 (REQ-WD-002/003)
  - 이 시점 이후 aaa NAS에 신설되는 모든 systemd 유닛은 root(system)-scope만 허용 — user-scope 신설 금지 정책 명문화(REQ-WD-006), watchdog가 무력화된 user-scope 유닛 패턴의 재발 방지 근거로 문서화

- aaa-analyzer 일일 모델 정체 감지 배선 — 컨테이너 모델 마운트 + 관측 경로 (SPEC-ANALYZER-TRAIN-STALENESS-001 M2/M6, REQ-ATD-*)
  - `docker-compose.yml` analyzer 서비스에 활성 모델 디렉토리 read-only 바인드 마운트 추가 — `${AAA_HDD_BASE}/models/active:/mnt/models:ro`(staging 제외). host 경로는 NAS 실측으로 확정(`docker inspect` + `find` + `getfacl`, 2026-08-27) — 트레이너 SMB 쓰기 프로세스(`train_smb`) 소유, 777 (AC-ATD-002)
  - `scripts/init-nas.sh`에 해당 디렉토리 group 읽기 권한 확보 로직 추가 — `chgrp $ANALYZER_UID` + `chmod g+rX`(소유권 비이전). 현재 777이라 즉시 필요하진 않으나 트레이너 측 권한 강화에 대비한 방어적 장치 (AC-ATD-004)
  - vmalert 신규 그룹 `analyzer-model-staleness`(기존 `analyzer-training-automation`과 분리) 알림 2종 — `AnalyzerModelStale`(`aaa_analyzer_model_stale == 1`, per-combo 정체 즉시 통지), `AnalyzerModelStaleScanSilent`(`absent_over_time(aaa_analyzer_model_stale[25h])`, 24h 케이던스 + 1h 여유 데드맨) (AC-ATD-011)
  - 유닛테스트는 기존 샤드 2개(`rules_test_analyzer.yaml` / `_slow.yaml`)에 케이스 추가 — GATE-001이 같은 파일명을 선점하고 있어 신규 파일 대신 확장. 11샤드 전체 `vmalert-tool unittest` SUCCESS, `check-alert-coverage.sh` 죽은 참조 0건. 25h 시뮬레이션 실측 1.9초 (AC-ATD-012)
  - 알려진 한계: `absent_over_time()`은 시계열 소실만 감지한다 — analyzer 프로세스가 살아있는 채로 cron만 조용히 멈추면 `prometheus_client` Gauge가 마지막 값을 계속 노출하므로 감지되지 않는다. 실제 감지 대상은 스크랩 타깃 완전 두절뿐(룰 YAML 주석에도 명시)
  - 배포: `rules.yml`은 CD 자동 반영(REQ-CD-006) — NAS vmalert에 2종 룰 로드 확인 완료. `docker-compose.yml`·`init-nas.sh`는 항상 수동 적용 대상이며 운영자 작업 대기 중
- CI/CD 룰셋 강화 — infra 스코프 (SPEC-INFRA-CICD-002)
  - `ci.yml`에 `pull_request` 트리거 추가 — PR에서 머지 전 실제 CI 검증(`status-check` job)
  - `main` 브랜치 룰셋(`main-protection`) 신설 — 선형 히스토리 강제, 강제 푸시/삭제 차단, `status-check` 상태 체크 필수, GitHub App(`aaa-ci-release-bot`)만 `bypass_actors`로 등재해 보호된 `main`을 우회
  - `tag-protection` 룰셋 신설(`refs/tags/v*`) — 릴리스 태그 삭제·재태그 차단
  - `dependabot-auto-merge.yml` 신규 — non-major Dependabot PR을 CI 통과 후 자동 머지(`dependabot/fetch-metadata` + `gh pr merge --auto --rebase`), `dependabot.yml`에 3일 쿨다운 추가
  - `aaa-collector`/`aaa-notifier`/`aaa-analyzer` 3개 서비스 레포에도 동일한 룰셋·App 우회·`workflow_run`→태그 트리거 전환·커밋백 제거·`concurrency` 그룹·`persist-credentials: false` 적용(레포별 상세는 각 레포 CHANGELOG 참조). 4개 레포 공통으로 "Allow auto-merge" 저장소 설정을 활성화(기본 비활성으로 확인되어, M6 자동 머지가 항상 실패했을 결함을 사전 수정)
- aaa-analyzer 주간 챌린저 게이트 관측 배선(SPEC-ANALYZER-TRAIN-GATE-001 M6) — 스크랩 + 알림 룰 2계층 (REQ-ATG-*)
  - VictoriaMetrics 스크랩 잡 신설 — `job_name: analyzer`, `/metrics`, `aaa-analyzer:8000` (AC-ATG-013)
  - vmalert 신규 그룹 `analyzer-training-automation`(30s interval) 알림 3종 — `AnalyzerTrainingWeeklySilent`(8일 무발화 데드맨), `AnalyzerTrainingRunFailed`, `AnalyzerTrainingHeldBack` (AC-ATG-014)
  - 신규 유닛테스트 샤드 2개(`rules_test_analyzer.yaml`/`_slow.yaml`) — 기존 8샤드 0 회귀 확인
- MySQL 백업 시스템 신설 — mysqldump 풀 덤프(매일 05:00 KST) + binlog 아카이브(매시 05분) 조합의 PITR(Point-In-Time Recovery) 체계 (SPEC-INFRA-DB-BACKUP-001, REQ-BK-*)
  - 전용 백업 계정(`backup@%`) 최소권한 GRANT 정의 — `config/mysql/grants/backup-grants.sql` (REQ-SEC-001)
  - `scripts/backup-mysql.sh --mode=full|binlog` — GFS 세대 보존(일간 7 / 주간 4 / 월간 6) 자동 등급 판정 + binlog 회전·복사·프루닝 (REQ-BK-001~012)
  - `aaa-backup-daily.timer` / `aaa-backup-binlog.timer` systemd USER 유닛(sudo 불요) — 매일 05:00:00 / 매시 05분 자동 발화, 백업 디렉토리는 컨테이너에 read-only 마운트 (REQ-BK-020, REQ-BK-021)
  - 데드맨 스위치 메트릭(`aaa_backup_last_success_timestamp_seconds{mode="full"|"binlog"}`) + vmalert 알림 룰 — 풀 덤프 28시간, binlog 6시간 초과 시 알림 (REQ-VF-001, REQ-VF-002, REQ-VF-005)
  - 월 1회 자동 복원 드릴(`aaa-backup-restore-drill.sh/.timer`, 매월 1일 05:30 KST) — throwaway 컨테이너에 최신 풀 덤프를 복원해 테이블 수·핵심 테이블 행 수·데이터 신선도 검증 (REQ-VF-004)
  - `docs/RUNBOOK-mysql-pitr.md` 신규 — PITR 복구 6단계 절차 + `mysqlbinlog` 온디맨드 확보 절차(throwaway `oraclelinux:9-slim` 경유) 문서화 (REQ-DOC-002)
  - `docs/TECHSPEC.md` §10.6 데이터 백업 정책 갱신 — 매일 05:00 KST + GFS 보존 반영 (REQ-DOC-001)
  - CI/CD 백업 저장 위치 SSD → HDD(`${AAA_HDD_BASE}/backups/mysql/`) 이전 (REQ-CD-*)

### Changed

- aaa-collector Flyway 자격증명 전달 방식을 `docker exec -e MYSQL_PWD=...`(프로세스 환경변수 노출)에서 `--defaults-extra-file`(ro 마운트 시크릿 파일) 방식으로 변경 — 이원 관례(자동화=defaults-extra-file / 수동 root 1회성=기존 관례) 문서화 (REQ-MIG-001, REQ-MIG-002)
