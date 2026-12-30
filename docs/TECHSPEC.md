# TECHSPEC: AAA (Algorithmic Alpha Advisor)

> 최초 작성: 2026-02-22
>
> **상위 문서**: [PRD.md](PRD.md)
> **원칙**: PRD와 충돌 시 PRD가 우선한다.
>
> 이 문서는 PRD가 정의한 "무엇을"을 "어떻게" 구현하는지 기술한다.
> 구현자가 설계 의도를 이해하고 코딩을 시작할 수 있어야 한다.

---

## 목차

1. [시스템 아키텍처](#1-시스템-아키텍처)
2. [기술 스택](#2-기술-스택)
3. [데이터 수집](#3-데이터-수집)
4. [DB 스키마](#4-db-스키마)
5. [Redis 설계](#5-redis-설계)
6. [ML 파이프라인](#6-ml-파이프라인)
7. [피처 엔지니어링](#7-피처-엔지니어링)
8. [알림 필터 파이프라인](#8-알림-필터-파이프라인)
9. [주문 실행 흐름](#9-주문-실행-흐름)
10. [배포 환경](#10-배포-환경)
11. [성능 지표 측정](#11-성능-지표-측정)
12. [보안](#12-보안)

---

## 1. 시스템 아키텍처

### 1.1 서비스 구성

```
┌─────────────────────────────────────────────────────────────┐
│                        aaa-infra                            │
│              (Docker Compose, 공통 인프라)                    │
└─────────────────────────────────────────────────────────────┘
         │                │               │              │
         ▼                ▼               ▼              ▼
┌──────────────┐  ┌──────────────┐  ┌──────────┐  ┌──────────┐
│ aaa-collector│  │ aaa-analyzer │  │aaa-notif │  │aaa-trader│
│  (Phase 1)   │  │  (Phase 2)   │  │ (Phase 3)│  │(Phase 4) │
│ Java 21      │  │ Python 3.14  │  │ Java 21  │  │ Java 21  │
│ Spring Boot  │  │ FastAPI      │  │ Spring   │  │ Spring   │
└──────┬───────┘  └──────┬───────┘  └────┬─────┘  └────┬─────┘
       │                 │               │              │
       └─────────────────┴───────────────┴──────────────┘
                                 │
              ┌──────────────────┼──────────────────┐
              ▼                  ▼                   ▼
       ┌────────────┐    ┌──────────────┐    ┌────────────┐
       │  MySQL 8.4 │    │  Redis 8.12  │    │  외부 API  │
       │  (단일 DB) │    │(Streams+캐시)│    │  KIS/FRED/ │
       └────────────┘    └──────────────┘    │  DART 등   │
                                             └────────────┘
```

### 1.2 서비스 간 통신 흐름

| 통신 경로 | 방식 | 비고 |
|-----------|------|------|
| collector → analyzer | Redis Streams | 일봉 수집 완료 이벤트 |
| collector → MySQL | JDBC | 배치 데이터 직접 저장 |
| collector → Redis | Lettuce | 틱 발행 (타이밍 평가용), 캐시, 카운터 |
| analyzer → MySQL | SQLAlchemy | 추론 결과 저장 |
| analyzer → Redis Streams | redis-py | 매매 신호 발행 |
| notifier → Redis Streams | Lettuce | 신호 구독 |
| notifier → Redis Streams | Lettuce | 실시간 체결/호가 틱 구독 (타이밍 평가) |
| notifier → Telegram API | HTTP | 알림 발송 |
| trader → Redis Streams | Lettuce | 알림 이벤트 구독 |
| trader → KIS API | HTTP | 주문 실행 |
| trader → Telegram Bot API | HTTP (Long Polling) | 명령 수신 |

**저장 전략**:
- WebSocket 실시간 데이터 → Redis Streams (타이밍 평가용 틱 발행, 틱 원본 비보관)
- REST 배치 데이터 → MySQL 단독 저장
- 서비스 간 직접 HTTP 호출 없음 (Redis Streams 경유)
- 데이터별 저장 위치·보관 기간 상세는 [3.6절](#36-데이터-보관-정책) 참조
- 전체 Redis Streams 목록은 [5.1절](#51-redis-streams-서비스-간-이벤트-버스) 참조

### 1.3 안전 모드 (Safe Mode)

자동 복구 상한 초과 시 장애 모듈만 비활성화하고, 나머지 파이프라인은 정상 운영한다.

**격리 단위**

| 서비스 | 모듈 | 비활성화 시 영향 |
|--------|------|-----------------|
| collector | KIS Access Token (isa, REST) | 해당 계좌 REST API 호출 차단, 나머지 계좌·WebSocket·ML 추론·알림 정상 |
| collector | KIS Approval Key (계좌별, WebSocket) | 해당 계좌 WebSocket 세션 실시간 틱 수집 중단, REST 배치·ML 추론·알림 정상 |
| collector | 외부 API (환율/VIX 등) | 해당 피처 Fallback 또는 stale, 나머지 정상 |
| analyzer | ML 추론 | 신호 생성 중단, 수집·알림(기존 신호)·주문 정상 |
| notifier | 텔레그램 발송 | 알림 큐잉, 복구 후 요약 발송 |

**텔레그램 장애 큐잉 정책** ([PRD 10.4절](PRD.md#104-장애-알림-기준) 참조)

| 항목 | 정책 |
|------|------|
| 큐잉 저장소 | Redis List (`queue:telegram:pending`) |
| 보존 기간 | 최대 24시간 (이후 자동 삭제) |
| 복구 후 발송 | 큐에서 FIFO로 꺼내 요약 메시지 1건으로 묶어 발송 |
| 요약 형식 | "장애 기간: {시작}~{종료}, 미발송 {N}건" + 이벤트 목록 (최대 10건, 초과 시 건수만 표기) |
| Phase 적용 | Phase 3 (notifier 구현 시) |

**상태 관리**

- 저장소: Redis key (`safe_mode:{service}:{module}[:{대상}]`, 예: `safe_mode:collector:token:isa`, `safe_mode:notifier:telegram`)
- 값: `ON` / `OFF`
- 진입·해제 시 시스템 채널(텔레그램) 즉시 알림
- 상세 구현: [TBD]

**진입 조건**

| 조건 | 예시 |
|------|------|
| 자동 복구 상한 초과 | WebSocket 재연결 [TBD]회 연속 실패 (초기 기본값 범위: ~5회) |
| 외부 API Fallback 소진 | 모든 Fallback 체인 실패 |
| 자원 임계치 3단계 도달 | 디스크/RAM/CPU (10.5절 참조) |

**해제 조건**

- 운영자 수동 해제 (텔레그램 명령)
- 자동 해제: [TBD] (구현 시 결정)

**수동 개입 절차** ([PRD 10.2절](PRD.md#102-수동-개입-기준) 참조)

| 단계 | 행동 |
|------|------|
| 1. 원인 확인 | Alertmanager 경보 수신 → 서비스 로그에서 장애 원인 파악 |
| 2. 조치 | 원인에 따라 서비스 재시작, 설정 변경 등 수행 |
| 3. 안전 모드 해제 | 조치 완료 후 해제 |
| 4. 정상 복귀 확인 | 해제 후 최소 1개 수집 주기(5분) 동안 수집 건수 정상 여부 확인 |

### 1.4 텔레그램 채널 아키텍처

매매봇과 시스템봇을 독립 토큰·커넥션으로 분리하여, 매매봇 장애 시에도 시스템 알림을 정상 수신한다.

**봇 분리**

| 봇 | 용도 | 발신 서비스 |
|----|------|-------------|
| 매매봇 | Tier 1/2 신호 알림, 인라인 버튼, 주문 결과, 주문 명령 수신, 일일 리포트 | notifier, trader |
| 시스템봇 | 장애 알림, 안전 모드, 자동 복구 결과, 자원 경고, CD 배포 실패 알림, 수집 정상성 알림 | CD 워크플로(GitHub Actions), Alertmanager(OBSV-001) |

**현재 구성** (2026-06-20): 시스템봇 = `@aaa_notifier_bot`(BotFather, 1:1 DM, 표시이름 `AAA System`). 원래 notifier용으로 만든 봇을 시스템봇으로 재배정 확정 — CD·OBSV가 토큰 공유, 코드는 토큰만 참조(봇 username 미참조). 매매봇은 Phase 3 신규 생성(`TELEGRAM_TRADE_BOT_TOKEN`). chat_id는 운영자 user id로 두 봇 공통.

**시스템봇 발신 경로 확정**:
- 시스템 알림(장애·안전 모드·수집 이상·자원 경고)은 vmalert → Alertmanager → 시스템봇 경로로 일원화한다
- notifier 자체 장애 포함 모든 서비스의 시스템 알림을 vmalert가 감지하여 발송한다
- notifier는 매매봇(TELEGRAM_TRADE_BOT_TOKEN)만 사용한다 — 시스템봇 토큰을 보유하지 않는다

**독립성 보장**:
- 각 봇은 별도 Bot Token으로 운영
- 한쪽 봇의 토큰 만료·rate limit·장애가 다른 봇에 영향 없음
- 환경 변수로 토큰 분리 관리
- [TBD - Phase 3 착수 전] 봇 토큰 유출 시 대응 절차 정의 (BotFather 즉시 재발급 → **토큰 사본 전체 교체**: GitHub Actions repo secret `TELEGRAM_SYSTEM_BOT_TOKEN` + NAS 값-전용 파일 `${AAA_SSD_BASE}/secrets/alertmanager.bot_token` → 서비스/워크플로 재적용)

---

## 2. 기술 스택

### 2.1 서비스별 스택

| 서비스 | 언어/런타임 | 프레임워크 | 빌드 도구 |
|--------|------------|-----------|-----------|
| aaa-collector | Java 21 (Virtual Threads) | Spring Boot 3.5.11 | Gradle Kotlin DSL |
| aaa-analyzer | Python 3.14 | FastAPI | uv |
| aaa-notifier | Java 21 (Virtual Threads) | Spring Boot 3.5.11 | Gradle Kotlin DSL |
| aaa-trader | Java 21 (Virtual Threads) | Spring Boot 3.5.11 | Gradle Kotlin DSL |

### 2.2 인프라 스택

| 구성 요소 | 버전 | 용도 |
|-----------|------|------|
| MySQL | 8.4 LTS | 주 데이터 저장소 |
| Redis | 8.12 | Streams (서비스 간 통신) + 캐싱 + 카운터 |
| Docker Compose | - | 컨테이너 오케스트레이션 |

### 2.3 공통 규칙

- **시간대**: 모든 서비스 KST(Asia/Seoul) 통일. UTC 사용 금지
  - 외부 API(미국 거래소, FRED 등) 수신 타임스탬프는 KST로 변환 후 저장한다
  - 변환 기준: 각 소스의 명시적 타임존 정보 우선, 없으면 거래소 로컬 타임(NYSE/NASDAQ: ET) 기준 적용
  - ET 변환 시 고정 오프셋(`-5h`/`-4h`) 사용 금지. 반드시 `ZoneId.of("America/New_York")` 사용 (DST 자동 처리)
  - KIS API 해외 일봉 응답에는 현지 시각(EST/EDT)이 KST와 함께 포함된다. 현재는 KST만 저장하되, 향후 intraday 시간 기반 피처 도입 시 현지 시각도 수집 가능
  - ML 피처 계산 시 `created_at` 등 DATETIME 타임스탬프가 아닌 `trade_date DATE` 컬럼을 조인 키·정렬 기준으로 사용한다 (DST 전환일 오류 원천 차단)
  - 상세: [ADR-009](ADR/ADR-009-kst-timezone-strategy.md)
- **스케줄링**: `@Scheduled`를 사용하는 Java 서비스는 cron 표현식만 사용 (`fixedDelay` 금지 — Virtual Threads 버그: Spring Framework #31900, #31749). Python 서비스(analyzer)는 APScheduler cron 사용. Redis Streams 이벤트 구독은 스케줄링이 아닌 별개 메커니즘으로 이 규칙 적용 대상 아님
  - 상세: [ADR-008](ADR/ADR-008-virtual-threads-scheduling.md)
- **로깅**: Java 서비스 파일 appender는 ECS JSON 포맷 출력, 콘솔 appender는 plain text 유지. 민감 정보는 `SafeMdc` + ArchUnit 조합으로 구조적 마스킹
  - **마스킹 전략**: `SafeMdc`가 `MDC.put()` 시점에 자동 마스킹(1차), ArchUnit이 `MDC.put()` 직접 호출을 빌드 타임에 차단하여 `SafeMdc` 경유 강제(2차)
  - **마스킹 포맷**:

    | 정보 유형 | 노출 규칙 | 예시 |
    |-----------|-----------|------|
    | App Key | 앞 4자 + 뒤 4자 | `PSKd****q1xG` |
    | App Secret | 앞 4자만 | `s3cr****` |
    | Access Token | 앞 4자 + 뒤 4자 | `eyJh****ab3c` |
    | Bot Token | 앞 4자만 | `7312****` |
    | 계좌번호 | 뒤 2자리만 | `****01` |
  - **Virtual Threads MDC**: MDC는 부모→자식 스레드 자동 상속 안 됨. 자식 스레드에서 `TraceIdManager.set()` 별도 호출 필요
  - **로그 파일 롤링**: 최대 1GB / 보존 30일 / 총 용량 cap 50GB / gzip 압축
  - 상세: [ADR-011](ADR/ADR-011-structured-logging-strategy.md)
- **OS 레벨 로그 보존(MySQL/Redis 및 non-Java 서비스)**: `aaa-log-cleanup.timer`(systemd system(root) scope, 매주 일요일 06:30 KST)가 `${AAA_HDD_BASE}/logs/{mysql,redis}` 2개 호스트 마운트 디렉토리에 대해 mtime 기준 30일 초과 파일을 삭제한다
  - 위 ADR-011의 로그 로테이션 목표(최대 1GB/보존 30일/총 cap 50GB)는 `aaa-collector`/`aaa-notifier`의 logback `rollingpolicy`(애플리케이션 레벨 자체 회전)에 적용되며, MySQL/Redis는 자체 회전 메커니즘이 없어 이 OS 레벨 mtime 백스톱으로 별도 방어한다
  - `aaa-analyzer`는 별도 Python 네이티브 메커니즘(`RotatingFileHandler`/`TimedRotatingFileHandler`)으로 다루며 이 OS 레벨 정리 대상이 아니다
  - 상세: `SPEC-INFRA-LOG-CLEANUP-001`, `scripts/aaa-log-cleanup.sh`/`.service`/`.timer`
- **패키지 구조**: Java 서비스는 Package by Feature 구조 채택
  - 도메인 피처 패키지는 해당 도메인의 모든 레이어(controller, service, repository, dto 등)를 포함한다
  - `common` 하위는 목적 단위로 분리 (`logging`, `exception`, `config` 등)
  - 유틸 클래스는 `common.utils`로 통합하지 않고 해당 기술 관심사 패키지에 배치 (예: 로깅 유틸 → `common.logging`)
  - 상세: [ADR-010](ADR/ADR-010-package-by-feature.md)
- **코드 품질**: Java 서비스는 Spotless + SpotBugs(FindSecBugs) + PMD 조합 적용
  - Spotless: Google Java Format AOSP 기준 코드 포맷 자동 적용
  - SpotBugs + FindSecBugs: 바이트코드 기반 버그·보안 취약점 탐지 (CI에서 실행)
  - PMD: 소스코드 기반 품질 규칙 검사 (bestpractices, errorprone, codestyle, design, multithreading, performance)
  - pre-commit hook: `./gradlew spotlessCheck pmdMain pmdTest` 자동 실행
  - 상세: [ADR-007](ADR/ADR-007-code-quality-toolchain.md)
- **Trace ID**: 모든 서비스는 요청/이벤트 처리 시 `trace_id`를 생성하여 로그에 포함한다. Redis Streams 메시지 헤더를 통해 서비스 간 전파한다
  - 생성 방식: UUID v4
  - Redis Streams 헤더 key: `trace_id`
  - 수신 측: 메시지에 `trace_id`가 있으면 그대로 사용, 없으면 새로 생성
- **외부 API 응답 검증**: 외부 API(KIS, yfinance, FRED 등) 응답 데이터는 DB 저장 전 기본 유효성 검증을 수행한다
  - 필수 필드 null/empty 체크
  - 가격 데이터: 0 이하 값 거부
  - 극단값 필터: 전일 대비 변동률이 임계치 초과 시 로그 경고 후 저장 (임계치는 구현 시 확정)
  - 검증 실패 시: 해당 건 저장 제외 + 로그 기록

---

## 3. 데이터 수집

### 3.1 KIS API 제약 및 수용 설계

**API 제약 수치** (2025-04-28 기준)

| 항목 | 제한 | 산출 근거 |
|------|------|-----------|
| REST Rate Limit | 초당 20건 / 계좌 | 5계좌 × 20 = 초당 100건 |
| WebSocket 구독 | 세션당 41건 | 국내/해외/파생 합산 |
| WebSocket 세션 | 계좌(앱키)당 1세션 | 5계좌 = 최대 5세션 ([PRD 7.1절](PRD.md#71-kis-api-제약) 참조) |
| WebSocket 최대 구독 | 5세션 × 41건 = 205건 | 종목+호가 동시 구독 시 1종목 = 2건 소모 |

**종목 수 상한 계산**

- 체결+호가 동시 구독: 1종목 = 2건 → 5세션(205건) ÷ 2 = **최대 102종목** WebSocket 실시간 구독 가능
- REST 배치: 초당 100건 여유. 관심 종목 × API 수로 시간당 요청량 계산하여 관리

**WebSocket 구독 대상 선정**

- 매수 대상: ML 등급이 BUY 또는 STRONG_BUY인 종목
- 매도 대상: ML 등급이 SELL 또는 STRONG_SELL인 종목
- 장 시작 전 MySQL에서 대상 종목 목록을 조회하고, 해당 종목만 체결(H0STCNT0) + 호가(H0STASP0) 구독
- HOLD 종목 및 C/F등급 종목: WebSocket 구독 제외
- 대상 종목 수는 ML 등급 분포에 따라 유동적 (통상 수~수십 종목, 102종목 상한 내)

**Phase 1 임시 구독 정책**: ML 모델이 없는 Phase 1에서는 A·B등급 전 종목을 구독 대상으로 사용한다. 102종목 상한 초과 시 임의로 상한까지 절삭하여 구독한다. Phase 2에서 ML 등급 기반 선정으로 전환한다.

**등급 전환 시 데이터 보정**

- C→A/B 전환 시: 전환 시점부터 ML 추론 대상에 포함. 일봉 데이터는 REST로 이미 수집되어 있으므로 즉시 추론 가능
- 풀링 모델은 종목별 독립 모델이 아니므로 별도 학습 대기 기간 불필요

### 3.2 KIS API 국내 수집 상세

| 데이터 | 수집 방식 | 주기 / 비고 |
|--------|-----------|-------------|
| OHLCV (일봉) | REST | 다음 개장일 07:00 KST 1회(대상 = 오늘 이전 마지막 개장일) — 주3 참조 |
| 실시간 체결 | WebSocket (`H0STCNT0`) | 틱 → Redis Streams 발행 (타이밍 평가용) |
| 실시간 호가 | WebSocket (`H0STASP0`) | 틱 → Redis Streams 발행 (타이밍 평가용) |
| 프로그램매매 | REST | 일별 배치. 투자자별 매매동향과 중복도 높아 WebSocket 제외 |
| 투자자별 매매동향 | REST | 5개 이상 API, 기관/외국인/개인 |
| 공매도 | REST (`short_sale_domestic`, `short_sale_overseas`) | 일별 |
| 신용잔고/대차거래 | REST | 3개 이상 API |
| 재무제표 | REST | 7개 이상 API: 매출/영업이익/EPS/BPS/ROE 등 |
| 업종지수 | REST (U 전용 `inquire-daily-indexchartprice`) | KOSPI(0001)/KOSDAQ(1001) 종합. **주식 일봉 API(J) 사용 불가** — 아래 주1 참조 |
| 금리종합 | REST (`comp_interest`) | 단기 시장금리 (국내 CD·콜 등 + 해외 금리지표) — 국고채/회사채 미반환(실측), ECOS로 보강 |
| 증시자금종합 | REST (`mktfunds`) | 고객예탁금/신용잔고/MMF |
| 배당/증자/분할 | REST | ksdinfo 계열 12개 이상 API |
| 투자의견/추정실적 | REST (`estimate_perform`, `invest_opinion`) | |
| 뉴스 (제목만) | REST (`news_title`) | 본문 없음 |

> **주1 (지수 OHLCV는 U 전용 API로만 수집 — SPEC-COLLECTOR-BATCH-003 실측 2026-06-14)**: 지수(KOSPI/KOSDAQ 종합 등) OHLCV는 **U 전용 API `inquire-daily-indexchartprice`(TR `FHKUP03500100`, `FID_COND_MRKT_DIV_CODE=U`)** 로 수집한다. 주식 일봉 API `inquire-daily-itemchartprice`(TR `FHKST03010100`, `FID_COND_MRKT_DIV_CODE=J`)는 지수코드에 대해 `rt_cd=0`(정상처리)이지만 **`output2`가 빈 배열(0건)** 을 반환하므로 지수 수집에 사용할 수 없다. 실호출 확인: 코드 `0001` → J API 0건 / U API 9건(예: `20260612` 종가 8123.62); 대조군 주식 `005930` → J API 9건(주식은 J 정상). 코스피 종합=`0001`, 코스닥 종합=`1001`(KIS 업종코드표).
>
> **주2 (per-stock 일봉/수급 배치 대상은 asset_type IN (STOCK, ETF)로 한정 — SPEC-COLLECTOR-BATCH-003 실측)**: per-stock 일봉/수급 배치(`daily_ohlcv`·`investor_trend`·`short_sale_domestic`·`credit_balance`)의 수집 대상은 `asset_type IN (STOCK, ETF)`로 한정한다. `asset_type=INDEX` 종목은 watchlist sync가 `stocks`에 이미 등록(시장축 종목)하나, per-stock 배치가 이를 J API로 호출하면 빈 응답만 받아 rate-limit을 낭비하고 0건이 저장된다. 따라서 INDEX 종목은 per-stock 배치 대상에서 제외하고, 지수 OHLCV는 U 전용 경로(시장축 배치)로 수집한다.
>
> **주3 (KRX 애프터마켓 편입과 거래량 정의 — SPEC-COLLECTOR-AFTERMKT-001·002, [ADR-036](ADR/ADR-036-krx-after-market-daily-chain.md)·[ADR-037](ADR/ADR-037-krx-daily-next-open-day-0700.md))**: 일봉 → 투자자 매매동향 → 공매도 체인은 KRX 개장일 07:00 KST에 실행하고 대상 거래일은 오늘 이전의 마지막 개장일이다. KIS `J` 일봉은 거래일 16:05부터 애프터마켓 마지막 체결가를 종가로 보여 주다가 다음 개장일 아침에 정규장 값으로 되돌아가므로, 그 뒤에 수집한다. 확정 거래일 상한 C(t)(07:00이 지난 가장 최근 개장일의 직전 개장일)보다 늦은 종목 행과 당일 종목 행은 일일·캐치업·백필 어느 경로로도 저장하지 않는다(17:05 업종지수 경로는 이 가드 밖에 두고, 확정 게이트에서 애프터마켓 영향 여부를 측정해 예외 유지를 정한다). 애프터마켓 영향이 없는 신용잔고는 19:00 KST에 따로 수집한다. `daily_ohlcv.volume`은 KRX 단독 거래량으로, 정규장과 KRX 애프터마켓(16:00~20:00)을 포함하고 NXT는 제외한다(`FID_COND_MRKT_DIV_CODE=J`). `UN`(통합)은 거래량뿐 아니라 가격도 `J`와 다르므로, 거래량 정의 변경은 시장 코드 교체만으로 끝나지 않는다.
>
> UN 전환 미추진 (SPEC-COLLECTOR-VOLUN-001 rejected 2026-12-09)
>
> T0R(T+0 예비치 소급 정정) 배치는 매일 4,229행을 KIS 현재 값으로 다시 덮어쓰고 있어 제거한다.

### 3.3 KIS API 해외 수집 상세

| 데이터 | 수집 방식 | 주기 / 비고 |
|--------|-----------|-------------|
| OHLCV | REST | 장 마감 후 1회 |
| 실시간 체결 | WebSocket | 미국 0분 지연 (무료 실시간) |
| 호가 (10단계) | WebSocket | 미국 10단계 호가 (HDFSASP0, 71필드, 평문 — 실측 정정 2026-06-24) |
| 해외선물 | REST | ES, NQ, CL/WTI, VX(VIX 선물) |
| VIX 선물 실시간 | WebSocket (KIS) | VIX 지수와 괴리 있음, 보조 지표로 활용 |
| 배당/권리 | REST | 2개 API 조합 |
| 뉴스 (제목만) | REST (`news_title`, `brknews_title`) | 본문 없음 |

### 3.4 외부 API Fallback 체인

**환율 USDKRW 일봉**

| 순위 | 소스 | 특이사항 |
|------|------|---------|
| 1순위 (Primary) | 한국수출입은행 API | 매매기준율, 영업일 11시 갱신, 1000회/일. 도메인: `oapi.koreaexim.go.kr` (2025-06-25 변경) |
| 2순위 (Fallback 1) | 한국은행 ECOS API | 기준환율 |
| 3순위 (Fallback 2) | yfinance `USDKRW=X` | Close 부정확 버그 주의. 교차검증 용도 |

**VIX 일봉**

| 순위 | 소스 | 특이사항 |
|------|------|---------|
| 1순위 (Primary) | CBOE CDN CSV | `cdn.cboe.com/api/global/us_indices/daily_prices/VIX_History.csv` |
| 2순위 (Fallback 1) | FRED `VIXCLS` | Close만 제공 |
| 3순위 (Fallback 2) | yfinance `^VIX` | 15분 지연 |

**Pre/After-Hours 가격 스냅샷** ([ADR-030](ADR/ADR-030-extended-hours-gap-only-volume-deferred.md))

| 항목 | 내용 |
|------|------|
| 소스 | yahoo v8 chart (`interval=1m` + `includePrePost=true`) 단일 |
| 수집 단위 | 세션별 가격 스냅샷 2~3회/일 (1분봉 시계열은 저장하지 않음) |
| 거래량 | **미수집** — yahoo는 시간외 거래량을 구조적으로 0으로 반환 (ADR-030 실측) |

> 갭(가격) 산출에는 세션별 마지막 가격 스냅샷만 필요하므로 1분봉 시계열을 저장하지 않는다. 거래량 확보용이던 Alpaca/Polygon Fallback은 무료 티어 대표성·rate limit 한계로 도입하지 않는다(ADR-030). 명세: `api-specs/yahoo-finance/02-extended-hours.md`.

**yahoo 시간외 수집 안정화 전략**:
- 헤더: `User-Agent: Mozilla/5.0` 필수 (없으면 403)
- retry: 지수 백오프 재시도
- Rate Limit: 요청 간 2~3초 딜레이, 종목 순차 처리 (스냅샷 2~3회/일이라 시간외 세션 내 수용)
- 세션 마지막 `close` 추출: `meta.currentTradingPeriod`로 PRE/POST 구간 판정
- source 메타데이터: `source="YAHOO"`

### 3.5 단일 소스 외부 API

| API | 용도 | 비용 | 제한 |
|-----|------|------|------|
| FINRA Daily Short Sale Volume | 미국 공매도 일별 (`cdn.finra.org`) | 무료 | T+1 |
| FINRA Short Interest | 미국 공매도 반월 (`developer.finra.org`) | 무료 | ~2주 래그 |
| DART OpenAPI | 한국 기업 공시 | 무료 | Push 없음, 폴링 구현 필요. 분당 1000회 |
| 한국은행 ECOS | 한국 거시경제 (기준금리/CPI/GDP/실업률/경상수지) | 무료 | 통계별 갱신 주기 상이 |
| FRED API | 미국 거시경제 | 무료 | 120 req/min |

**FRED 주요 시리즈 ID**

| 지표 | Series ID | 주기 |
|------|-----------|------|
| GDP 성장률 | `A191RL1Q225SBEA` | 분기 |
| CPI | `CPIAUCSL` | 월 |
| 기준금리 | `DFF` | 일 |
| 실업률 | `UNRATE` | 월 |
| 국채 10년물 | `DGS10` | 일 |
| VIX | `VIXCLS` | 일 |

### 3.6 데이터 보관 정책

| 데이터 | 저장 위치 | 보관 기간 |
|--------|-----------|-----------|
| 실시간 체결/호가 (틱 원본) | 저장 안 함 | - |
| 틱 (타이밍 평가용) | Redis Streams | 소비 후 MAXLEN 초과분 자동 삭제 |
| 일봉 OHLCV | MySQL | 영구 보관 |
| 거시경제/수급/재무 데이터 | MySQL | 영구 보관 |

**WebSocket 유실 구간 처리**:
- WebSocket 재연결 성공 직후, 유실 기간 동안의 타이밍 알림 불가 상태를 로그에 기록
- 재연결 안정화 유예: 재연결 성공 후 최소 [TBD]초 동안 연결 상태를 확인 (초기 기본값 범위: ~30초)

**WebSocket 복원력 메커니즘** ([SPEC-COLLECTOR-WS-RESILIENCE-002](../../.moai/specs/SPEC-COLLECTOR-WS-RESILIENCE-002/spec.md), v1.81.0/v1.81.1):

| 메커니즘 | 동작 |
|----------|------|
| 유휴 감지 워치독 | 세션별 최종 수신 시각(틱·제어 메시지·PINGPONG 전체 포함) 추적, 30초 주기 스케줄 점검으로 유휴 임계값(기본 60초, 설정 가능) 초과 시 강제 재연결. 장 마감 시간대는 비활성화 |
| 인증 실패 서킷 브레이커 | 기존 안전 모드 TTL/백오프와 독립된 별도 카운터(30초 윈도우, 3회 임계값, 트립 시 최소 30초 재연결 지연)로 KIS 대상 재연결 폭주를 방지. 안전 모드 재진입 임계값(위 갱신 전략 표)과 상호 약화 없이 각자 독립적으로 유효 |

- 배경: 2026-09-28 half-open 소켓 인시던트 — 오류 로그 없이 18분 이상 틱 수신이 무음 중단된 사례에서 도입

**관심 종목 동기화**:

| 대상 | 시각 | 시간대 | 내용 |
|------|------|--------|------|
| KRX | 매일 08:25 | KST (`Asia/Seoul`) | 전체 관심종목 동기화 후 국내 등급 분류. 토큰 강제 발급(08:10)·캘린더 갱신(08:15)·게이트 갱신(08:20) 이후 |
| 미국 | 매일 08:50 | ET (`America/New_York`) | 전체 관심종목 동기화 후 해외 등급 분류 |

- 동기화 방식: KIS API → DB
- 동기화 실패 시: 직전 DB 목록 유지 + Micrometer counter 계측 → vmalert 경보 (Phase 2 SPEC에서 룰 정의)
- 종목 추가/삭제는 KIS MTS에서만 관리 (시스템 내 편집 불가)
- ML 등급 변경은 텔레그램 명령어로만 가능

**동기화 상세 흐름** (`WatchlistSyncService.sync()`):

| 단계 | 내용 |
|------|------|
| 1. 그룹 목록 조회 | KIS 관심종목 그룹 목록 API (`fetchGroups`) |
| 2. 그룹별 종목 조회 | VirtualThread 병렬 처리. 실패 그룹은 skip (best-effort) |
| 3. 중복 제거 | dedup 키: `jongCode + ":" + exchCode` |
| 4. Market 판별 | `fid_mrkt_cls_code` + `exch_code` → Market enum ([ADR-021](ADR/ADR-021-kis-market-code-mapping.md) 참조) |
| 5. 종목 기본정보 조회 | VirtualThread 병렬 처리. 실패 시 warn 로그 + null 반환 (해당 종목 StockInfo 없이 진행) |
| 6. upsert | `WatchlistWriter.upsertAll()` (`@Transactional`) |

**5단계 종목 기본정보 조회 분기**:

| 조건 | 처리 |
|------|------|
| Market = KRX/US → INDEX | API 호출 없음 |
| `jongCode` M-prefix → COMMODITY | API 호출 없음 |
| Market = KOSPI/KOSDAQ | 주식기본조회 API (`CTPF1002R`) |
| Market = NASDAQ/NYSE/AMEX | 해외주식 상품기본정보 API (`CTPF1702R`) |

**6단계 upsert 분기**:

| 조건 | 처리 |
|------|------|
| 신규 종목 | INSERT. StockInfo 없으면 `assetType=STOCK` 기본값 |
| 기존 + 이름 변경 | `updateNameKoAndActivate()` |
| 기존 + 비활성 상태 | `activate()` |
| 기존 + 변경 없음 | no-op |
| Market 미판별 | skip |

### 3.7 시간외 데이터 수집 정책

**미국 Pre/After-Hours**

| 항목 | 정책 |
|------|------|
| 수집 방식 | 가격 스냅샷 2~3회/일 (실시간 스트리밍 아님). 거래량 미수집 ([ADR-030](ADR/ADR-030-extended-hours-gap-only-volume-deferred.md)) |
| ML 추론 | 시간외 전용 신호 생성 안 함 |
| 피처 활용 | 정규장 모델 입력 피처로만 사용 (갭 방향/크기). 거래량 이상치 피처는 보류 (ADR-030) |

**한국 장전/장후 시간외**

| 항목 | 정책 |
|------|------|
| 수집 방식 | 정규장 배치에 포함하여 수집. KRX 애프터마켓(16:00~20:00) 거래는 `J` 일봉 거래량에 포함되며, 일봉 체인은 가격이 정규장 값으로 되돌아간 뒤인 다음 개장일 07:00 KST에 실행 |
| ML 추론 | 시간외 전용 신호 생성 안 함 |
| 피처 활용 | 시간외 거래량을 수급 피처로 활용. 애프터마켓 거래량은 별도 항목 없이 일봉 거래량에 합산 |

**시간외 이벤트 알림 (미국 Pre/After-Hours 전용)**

한국 시간외는 갭 알림 대상에서 제외한다 ([PRD 4절](PRD.md#4-비목표-non-goals) 참조). 한국 시간외 거래량은 수급 피처 경로로만 활용한다.

**갭 계산 기준**

| 세션 | 기준 가격 | 갭 계산 |
|------|-----------|---------|
| Pre-Market | 전일 정규장 종가 | (Pre 현재가 - 전일 종가) / 전일 종가 × 100 |
| After-Hours | 당일 정규장 종가 | (AH 현재가 - 당일 종가) / 당일 종가 × 100 |

**비정상 거래량 계산 — 보류** ([ADR-030](ADR/ADR-030-extended-hours-gap-only-volume-deferred.md))

> 무료 데이터 소스로는 신뢰성 있는 미국 시간외 거래량을 확보할 수 없음이 실측으로 확인되어(yahoo 시간외 거래량 0, Alpaca IEX ~2.4% 대표성) 보류한다. 아래 설계는 거래량 소스 확보 시 재도입을 위해 보존한다.
>
> - 기준 통계량: 중앙값(Median) — 평균은 어닝일 거래량에 왜곡되므로 사용하지 않음
> - 기간: 직근 20영업일 동일 세션(Pre-Market / After-Hours) 전체를 하나의 버킷으로 계산
> - 계산: `volume_ratio = 금일 거래량 / 20영업일 중앙값`
> - 중앙값 0인 경우 (평소 시간외 거래 없는 종목): 배율 대신 절대 거래량 기준으로 전환, 최소 거래량 필터 충족 시 알림

**최소 거래량 필터 (Floor) — 보류** ([ADR-030](ADR/ADR-030-extended-hours-gap-only-volume-deferred.md))

> 거래량 기반 필터로, 비정상 거래량 계산과 함께 보류한다. 거래량 소스 확보 시 재도입을 위해 보존한다.
>
> 노이즈 방지를 위해 아래 조건을 모두 충족해야 알림을 발송한다.
>
> | 조건 | 기준 |
> |------|------|
> | 거래량 OR 거래대금 | [TBD] 주 이상 OR [TBD] $ 이상 |
> | 체결 건수 | [TBD] 건 이상 (수집 가능 시) |
>
> 모든 수치는 설정값으로 외부화하여 운영 중 조정 가능하게 구현한다.

**이벤트 태깅**

알림 메시지에 이벤트 컨텍스트를 태깅한다. 이벤트 유무로 임계값을 변경하지 않는다.

| 이벤트 | 데이터 소스 | 수집 주기 |
|--------|-----------|-----------|
| 어닝 (EARNINGS) | yahoo | 일 1회 배치 |
| 배당락일 (DIVIDEND_EX) | yahoo | 일 1회 배치 |
| 주식 분할 (STOCK_SPLIT) | yahoo | 일 1회 배치 |

- 이벤트 유효 기간: 이벤트일로부터 24시간
- 이벤트 API 장애 시: 태그 없이 알림 발송 (알림 기능 자체는 중단 없음)

**알림 임계값**

| 조건 | 임계값 | 알림 유형 |
|------|--------|-----------|
| 갭 | [TBD] % 이상 | 주의 환기 (매매 신호 아님) |
| 비정상 거래량 | — | 보류 ([ADR-030](ADR/ADR-030-extended-hours-gap-only-volume-deferred.md)) |
| 그 외 가격 변동 | - | 알림 없음 |

### 3.8 KIS API 토큰 관리

KIS API는 Access Token과 Approval Key 두 가지 토큰을 관리한다. 계좌(앱키)당 독립 발급·관리된다.

**토큰 종류 및 역할**

| 토큰 | 사용처 | 발급 주기 | 설명 |
|------|--------|----------|------|
| Access Token | REST API 호출 | 매일 08:10 KST 강제 발급 + 지연 발급 | 전 계좌(앱키 5개) REST 호출용. 배치 세션이 키를 나눠 쓴다 |
| Approval Key | WebSocket 세션 | 평일 08:10 KST | 5개 계좌 모두 필요 (5개 WebSocket 세션 운영) |

**설계 배경**: REST 배치는 5개 앱키를 나눠 쓰므로 모든 계좌에 Access Token이 필요하다. 08:10 강제 발급은 장 시작 전 모든 계좌에 KIS 발급 API를 호출해 토큰을 확보하고, 그 밖의 시각에는 캐시가 빈 계좌만 지연 발급한다. 주말에는 Access Token만 발급하고 Approval Key는 평일에만 발급한다. KIS는 6시간 안에 재호출하면 직전 토큰을 돌려준다고 문서화되어 있어(실측 없음), 강제 발급이 보장하는 것은 "호출"이지 새 토큰 수령이 아니다 ([SPEC-COLLECTOR-TOKEN-002](../../.moai/specs/SPEC-COLLECTOR-TOKEN-002/spec.md)).

**시크릿 보호**

인프라 컨테이너와 앱 서비스의 시크릿을 격리한다. MySQL/Redis 컨테이너는 각각 전용 env 파일만 수신하며, 앱 서비스는 `.env.common` + 서비스 전용 파일을 순서대로 지정한다.

| 파일 | 범위 | 주요 내용 |
|------|------|-----------|
| `.env.common` | 앱 서비스 전용 | MySQL host/port/database, Redis host/port, REDIS_APPUSER_USERNAME, REDIS_APPUSER_PASSWORD, TZ |
| `.env.mysql` | MySQL 컨테이너 전용 | MYSQL_ROOT_PASSWORD, MYSQL_DATABASE, 서비스별 DB 비밀번호 4개, TZ |
| `.env.redis` | Redis 컨테이너 전용 | REDIS_ADMIN_PASSWORD, REDISCLI_AUTH/REDISCLI_AUTH_USER, TZ |
| `.env.collector` | collector 전용 | collector DB 계정, KIS 수집용 앱키 5개, 외부 API 키 (변수명은 `aaa-collector` 레포 `.env.example` 참조) |
| `.env.analyzer` | analyzer 전용 | analyzer DB 계정 (변수명은 Phase 2 착수 시 `aaa-analyzer` 레포 `.env.example`에 작성) |
| `.env.notifier` | notifier 전용 | notifier DB 계정, 매매봇 토큰(TELEGRAM_TRADE_BOT_TOKEN) (변수명은 Phase 3 착수 시 `aaa-notifier` 레포 `.env.example`에 작성) |
| `.env.trader` | trader 전용 | trader DB 계정, KIS 주문용 앱키, 매매봇 토큰, 화이트리스트 (변수명은 Phase 4 착수 시 `aaa-trader` 레포 `.env.example`에 작성) |

`TELEGRAM_TRADE_BOT_TOKEN`은 notifier와 trader 양쪽에 중복 존재한다 (의도된 중복).

- 모든 `.env.*` 파일 권한: `chmod 600` (소유자만 읽기/쓰기)
- Git 커밋 방지: `.gitignore`에 `.env*` 패턴 등록 + pre-commit hook으로 이중 차단 (`.env.example`만 예외 처리)
- **`.env.example` 관리 전략**: `aaa-infra/.env.example`은 인프라 공통 변수만 관리, 서비스별 변수는 각 서비스 레포의 `.env.example`로 분리 관리 ([ADR-006](ADR/ADR-006-env-example-management-strategy.md) 참조)

**토큰 특성**

| 항목 | Access Token | Approval Key |
|------|-------------|--------------|
| 유효 기간 | 24시간 (KIS API 기준) | 24시간 (KIS API 기준) |
| 발급 API | `POST /oauth2/tokenP` | `POST /oauth2/Approval` |
| 발급 기준 | appkey + secret | appkey + secret |
| 발급 전략 | 매일 08:10 강제 발급(평일·주말) + 캐시가 빌 때 지연 발급 | 평일 08:10 일괄 |
| 계좌 수 | 5개 (앱키 5개 독립 관리) | 5개 (앱키 5개 독립 관리) |

**갱신 전략**

| 토큰 | 경로 | 동작 |
|------|------|------|
| Access Token | 강제 발급 (스케줄) | 매일 08:10 `@Scheduled` cron(평일·주말)으로 5개 계좌 병렬 발급. 캐시 유무와 무관하게 KIS를 호출하고 응답 토큰으로 캐시를 덮어쓴다. 직전 캐시와의 비교 결과(없음/같음/다름)를 로그로 남기며, 같은 토큰을 받아도 성공이다 |
| Access Token | 지연 발급 | `getValidToken(alias)` 호출 시 캐시가 비어 있으면 계좌 잠금 아래에서 재확인 후 발급. 캐시가 있으면 KIS를 호출하지 않는다 |
| Approval Key | 정상 (스케줄) | 평일 08:10 `@Scheduled` cron으로 5개 계좌 일괄 발급 (주말 미발급) |
| Approval Key | 방어 (핸드셰이크) | WebSocket 접속 승인 요청 자체가 거부(HTTP 401 상당) 시 즉시 재발급 후 재연결 |
| Approval Key | 방어 (SUBSCRIBE) | 핸드셰이크는 성공했으나 이후 SUBSCRIBE 응답 msg1에 `invalid approval` 수신 시, 문자열 접두사 분류로 탐지 → 캐시 무효화 → 재발급 → 기존 세션에 신규 키 주입(재연결 없이). Single-flight 가드 + 계좌(alias)별 최소 60초 재발급 간격 ([SPEC-COLLECTOR-WS-RESILIENCE-002](../../.moai/specs/SPEC-COLLECTOR-WS-RESILIENCE-002/spec.md)) |
| Access Token | 지연 발급 실패 | 최대 3회 재시도 (exponential backoff). 3회 모두 실패하면 해당 계좌 안전 모드 진입 |
| Access Token | 강제 발급 실패 (정책 B) | 최대 3회 재시도 후, 실패 확정 시점(잠금 안)에 해당 계좌 캐시에 토큰이 있으면 그 토큰을 유지하고 안전 모드에 진입하지 않는다. 캐시가 없으면 안전 모드 진입. 응답 검증 실패·잠금 타임아웃·인터럽트는 재시도 소진이 아니므로 안전 모드에 진입하지 않는다. 다른 계좌의 발급은 계속된다 |
| Approval Key | 일괄 발급 실패 | 재시도 없이 계좌별 경고 로그 후 다른 계좌 진행. 이후 위 WebSocket 방어 경로가 재발급한다 |

안전 모드 상태는 계좌별 게이지 `aaa_collector_safe_mode_active`로 계측한다 (CollectorSafeMode vmalert 룰).

**정책 B의 수용된 한계** (SPEC-COLLECTOR-TOKEN-002 §2.4)

- 정상 상태의 계좌는 08:10에 캐시가 이미 비어 있으므로(캐시 수명이 만료−5분), 강제 발급이 실패하면 기존과 똑같이 안전 모드로 들어간다. 정책 B가 캐시를 지켜 주는 것은 08:10에 캐시가 남아 있는 계좌뿐이다.
- 강제 발급이 실패하고 유효한 캐시도 없는 계좌는 안전 모드 TTL(1시간, 재진입 시 2시간·4시간) 동안 새로 열리는 KIS 배치 세션에서 빠지고, 남은 계좌가 그 세션을 처리한다.
- 5개 계좌가 모두 실패하는 상황은 다루지 않는다. 재시도용 별도 cron은 두지 않으며, TTL이 지나면 다음 세션에서 지연 발급이 다시 시도된다.

**동시성 제어**

| 항목 | 내용 |
|------|------|
| 제어 단위 | 계좌 단위 JVM 락 |
| 적용 경로 | Access Token 강제 발급과 지연 발급이 같은 계좌 잠금을 공유 — 동일 계좌 중복 발급 방지 (잠금 획득 타임아웃 60초) |
| 구현 방식 | JVM ReentrantLock (단일 인스턴스 배포 전제) |
| 전환 조건 | 다중 인스턴스 배포 결정 시 Redis 분산 락(SET NX + TTL)으로 교체 |

> 결정 배경: [ADR-013](ADR/ADR-013-token-refresh-lock-strategy.md)

**저장**

- Redis: `cache:kis:token:{계좌별칭}` (TTL = 토큰 만료 시각 기반)
- 계좌별칭: 계좌번호 대신 별칭 사용 (예: `isa`, `gold`, `pension`, `stock`, `dc`). 별칭 ↔ 계좌번호 매핑은 환경 변수(`.env`)에서만 관리
- 토큰 갱신 성공 시 Redis TTL 갱신
- **TTL 계산 규칙**: `TTL = (토큰 만료 시각 - 현재 시각) - 5분(안전 여유)`. TTL이 0 이하인 경우 기본값 1시간 적용 (방어 로직)

### 3.9 과거 데이터 백필 전략

Phase 2(ML 학습)에 필요한 과거 데이터를 Phase 1에서 사전 적재한다.

**백필 대상**

| 데이터 | 소스 | 범위 |
|--------|------|------|
| 일봉 OHLCV (국내/해외) | KIS REST API | 종목별 조회 가능한 최대 과거 |
| 수급 데이터 (투자자별 매매동향, 공매도, 신용잔고) | KIS REST API | 종목별 조회 가능한 최대 과거 |
| 거시경제 지표 | ECOS, FRED | 각 API 제공 범위 내 최대 과거 |
| 환율/VIX | Fallback 체인 (3.4절) | 각 소스 제공 범위 내 최대 과거 |

**백필 방식**:
- `backfill_status` 테이블에서 (대상 유형, 대상 코드, 데이터 테이블) 단위로 백필 상태 관리 (4절 스키마 참조)
- `@Scheduled` cron으로 하루 1회 실행: 미완료 항목 대상으로 과거 데이터 수집
- 슬라이딩 윈도우 방식: KIS API는 조회 기간과 무관하게 최신 100건만 반환하므로, 조회 종료일을 과거로 밀어가며 100건씩 소급 수집
- 종료 판단: 0건 반환(해당 날짜 이전 데이터 없음) 또는 100건 미만 반환(상장 초기 도달) 시 완료 처리. HTTP 오류·타임아웃은 실패 처리 (재시도 대상)
- 장애 복구: 마지막 수집 날짜를 기록하여 중단 지점부터 재개. DB 저장과 상태 업데이트를 동일 트랜잭션으로 묶어 중간 상태 방지. Upsert로 중복 무해 처리
- Rate Limit 준수하며 점진적으로 수집 (3.1절 제약 범위 내)

**완료 기준**:
- 모든 관심 종목·지표에 대해 `backfill_status` 전 항목이 완료 상태일 때

---

## 4. DB 스키마

각 Phase 구현 착수 전에 해당 서비스의 테이블 설계 의도를 이 섹션에 추가한다.
DDL 전문(컬럼 타입, 제약조건 등)은 Flyway 마이그레이션 SQL이 단일 소스이며, 이 섹션은 설계 의도·관계·인덱스 전략을 기술한다.

**타입 규칙**: 모든 시간 컬럼은 `DATETIME` 사용. `TIMESTAMP` 사용 금지 (2038년 문제).

**마이그레이션 전략** ([ADR-016](ADR/ADR-016-flyway-schema-migration.md)):
- aaa-collector가 전체 DB 스키마 마이그레이션 소유 (notifier·trader 테이블 포함)
- 마이그레이션 파일 위치: `aaa-collector/src/main/resources/db/migration/`
- 파일 네이밍: `V{번호}__{서비스접두사}_{설명}.sql` (예: `V1__collector_create_stocks.sql`)
- 실행 시점: collector 기동 시 `flyway` 계정으로 Flyway 자동 실행 → Hibernate `ddl-auto=validate` 이중 검증
- notifier·trader: `spring.flyway.enabled=false`

**접근 보안**:
- Flyway 전용 계정과 서비스 런타임 계정을 분리 ([ADR-016](ADR/ADR-016-flyway-schema-migration.md))
  - `flyway`: SELECT, INSERT, DELETE, CREATE, ALTER, DROP, INDEX, REFERENCES (Flyway 마이그레이션 전용. `spring.flyway.user`로 지정)
  - `collector`: SELECT, INSERT + UPDATE(stocks, stock_grades, short_sale_overseas, etf_metadata, backfill_status만). DELETE/DDL 없음 ([ADR-026](ADR/ADR-026-collector-grant-two-tier-model.md))
  - `notifier`: SELECT, INSERT + 필요 테이블 UPDATE. `notification_log`는 SELECT/INSERT만 (INSERT-ONLY)
  - `trader`: SELECT, INSERT + 필요 테이블 UPDATE. `order_log`는 SELECT/INSERT만 (INSERT-ONLY)
  - `analyzer`: SELECT, INSERT (trading_signals·signal_price_bands에 INSERT, 나머지는 SELECT)
  - `trainer`: SELECT-only(`aaa.*`, MacBook 터널 전용, `172.20.0.1` 고정 host — 6.2절 "MacBook → NAS MySQL 접속 보안" 참조)
- 서비스 런타임 계정에 DELETE/DDL 권한을 부여하지 않는다. DELETE가 필요한 경우 별도 ADR로 결정
- `order_log`, `notification_log` 테이블: 해당 서비스(trader, notifier)의 DB 사용자 권한에서 INSERT-ONLY를 DB 수준으로 강제
- 시계열 데이터 테이블은 `INSERT IGNORE`로 중복 방지하며 UPDATE를 사용하지 않는다 ([ADR-025](ADR/ADR-025-daily-ohlcv-raw-price-storage.md))
- root 계정 원격 접속 금지
- 포트(3306) 호스트 바인딩 금지 — Docker 내부 네트워크에서만 접근 (`expose` 기본, `ports` 미사용)
  - **예외(D-19, 2026-07-05 확정)**: `127.0.0.1:3306:3306` 루프백 한정 바인딩만 허용. NAS 자기 자신에서만 도달 가능하며 LAN/외부 미노출 — MacBook은 SSH 로컬 포트포워딩 터널 경유로만 접근(6.2절 "MacBook → NAS MySQL 접속 보안" 참조)
- 비밀번호는 `.env`로 관리 (3.8절 시크릿 보호 참조)

**예정 테이블 분류**

| 분류 | 테이블 (예정) | 담당 서비스 |
|------|--------------|------------|
| 종목 마스터 | `stocks` | collector |
| 종목 등급 | `stock_grades` | collector |
| 가격 데이터 | `daily_ohlcv` | collector |
| 시장 지표 | `market_indicators` | collector |
| 해외선물 | `futures_daily` | collector |
| 시간외 데이터 | `extended_hours` (1-8절 설계) | collector |
| 수급 데이터 | `investor_trend`, `short_sale_domestic`, `short_sale_overseas`, `credit_balance` | collector |
| 거시경제 | `macro_indicators` | collector |
| 재무제표 | `financials` | collector |
| 뉴스 | `domestic_news_headlines`, `overseas_news_headlines` | collector |
| 공시 | `disclosures` (1-8절 설계) | collector |
| 기업 이벤트 | `corporate_events` | collector |
| 투자의견 | `analyst_estimates` | collector |
| 수집 인프라 | `backfill_status` | collector |
| ML 신호 | `trading_signals` | analyzer |
| 신호 가격 밴드 | `signal_price_bands` ([6.6절](#66-가격-밴드-스윕-price-sweep--signal_price_bands)) | analyzer |
| 알림 이력 | `notification_log` | notifier |
| 주문 이력 | `order_log` | trader |

**테이블 범위 상세**:
- `daily_ohlcv`: 국내/해외 주식, ETF, 업종지수(KOSPI/KOSDAQ/KOSPI200), 시장지수(SPX/NDX) 포함. `asset_type` ENUM으로 구분. 일봉 전용
- `market_indicators`: 환율(USDKRW), VIX 등 일봉 OHLC 형태의 시장 지표. 주식과 변환 로직이 달라 별도 관리
- `futures_daily`: 해외선물(ES, NQ, CL/WTI, VX). 미결제약정 등 선물 전용 컬럼 포함, 만기 롤오버 처리
- `extended_hours`: 미국 Pre-Market/After-Hours **가격 스냅샷**(2~3회/일). `session` ENUM('PRE','AFTER')으로 구분. **거래량 컬럼 없음**(yahoo 시간외 거래량 구조적 0, [ADR-030](ADR/ADR-030-extended-hours-gap-only-volume-deferred.md)). 갭 % 계산은 소비측에서 수행. 스키마 설계는 1-8절(외부 API 수집)에서 정의
- `investor_trend`: 투자자별 매매동향. 외국인·기관·개인 3개 투자자 그룹으로 확정 (프로그램매매 컬럼 미포함 — KIS API 응답에 별도 제공되지 않음)
- `macro_indicators`: ECOS/FRED 거시경제 + 금리종합(`comp_interest`) + 증시자금종합(`mktfunds`). 지표 코드 + 날짜 + 값 구조
- `domestic_news_headlines`: 국내 뉴스 제목 ([7.5절](#75-뉴스-피처) 피처 계산용). V9에서 `news_headlines`로 생성 후 V26에서 RENAME(국내/해외 대칭 명명)
- `overseas_news_headlines`: 해외(미국) 뉴스 제목 (V27, `news_key` 유니크). 국내와 키·종목 구조 차이로 별도 테이블
- `disclosures`: DART 공시 데이터. 스키마 설계는 1-8절(외부 API 수집)에서 정의
- `corporate_events`: 배당/증자/분할/어닝 등 기업 이벤트 통합. `event_type` ENUM으로 구분
- `analyst_estimates`: 투자의견/추정실적

**스키마 상세 수준**:
- Phase 1 대상 테이블: 설계 의도, 주요 컬럼, 인덱스 전략을 기술. DDL 전문은 Flyway 마이그레이션(V1~)이 단일 소스
- Phase 2~4 대상 테이블 중 `order_log`: 테이블명 + 주요 컬럼 윤곽만 정의(trader Phase 4 시점 상세화 예정)
- `trading_signals`/`signal_price_bands`/`notification_log`는 DDL 상세를 별도 출처에서 정의: `trading_signals` 윤곽은 6.2절(추론 결과), `signal_price_bands` 윤곽은 6.6절, `notification_log` DDL 상세는 [SPEC-NOTIFIER-SCHEMA-001](../../.moai/specs/SPEC-NOTIFIER-SCHEMA-001/spec.md) 및 Flyway `V49__notifier_create_notification_log.sql` 참조

### 4.1 Phase 1 — Priority 1 테이블

#### stocks

종목 마스터. 국내/해외 주식, ETF, 업종지수를 통합 관리한다. 수집 대상 종목의 기준 정보를 담으며, 다른 시계열 테이블이 FK로 참조하는 중심 테이블이다. 지수는 watchlist sync가 `asset_type=INDEX`로 자동 등록한다 — 국내 종합지수는 `market=KRX`(코스피 `0001`, 코스닥 `1001`), 해외 지수는 `market=US`(SPX/COMP/.DJI 등). (SPEC-COLLECTOR-BATCH-003 실측 2026-06-14)

- **주요 컬럼**: `symbol`(종목코드), `market`(시장, Java ENUM → VARCHAR 저장), `asset_type`(자산유형, Java ENUM → VARCHAR 저장), `active`(수집 활성 여부·시장 유효성 축), `watchlist_removed_at`(관심목록 제거 시각, NULL=현재 수집 중), `delisted_at`(상장폐지일자, NULL=상폐 아님, set-only 비가역), `delisting_reason`(상폐 사유, Java ENUM → VARCHAR 저장: BANKRUPTCY/MERGER/VOLUNTARY/ETF_TERMINATION/UNKNOWN)
- **유니크 키**: `(symbol, market)` — 동일 종목코드가 시장별로 존재 가능 (예: 삼성전자 KRX vs OTC)
- **인덱스**: `(market, asset_type)` — 시장별·자산유형별 수집 대상 필터링 최적화. `(active, watchlist_removed_at)` — `findAllActive*` 2축 필터 쿼리 최적화 (SPEC-COLLECTOR-WLSYNC-008)
- **설계 결정**: `active` 필드로 상장폐지·거래정지 종목을 논리 삭제 처리. 물리 삭제 시 FK 참조 무결성 파괴 방지. 종목 메타데이터(상장 여부, 종목명 등) 변경 시 UPDATE 사용 — 종목당 현재 상태 1건만 유지하는 마스터 테이블이므로 시계열 테이블의 INSERT IGNORE 원칙 비적용. `watchlist_removed_at`은 관심목록 이탈 시각 추적 전용 — `active`(상장폐지·거래정지)와 역할 분리 ([ADR-022](ADR/ADR-022-watchlist-sync-stocks-update-strategy.md) 결정 5). `delisted_at`/`delisting_reason`은 `active=false`의 사유 메타데이터이며 쿼리 필터 축이 아니다(3축 금지) — KIS 종목 기본정보 응답(CTPF1002R/CTPF1702R, 이미 호출 중)에서 상폐/거래정지 판정 필드를 파싱해 반영하며 신규 API 호출은 없다. 상폐는 `delisted_at` set-only(비가역), 거래정지만은 `active` 가역 (SPEC-COLLECTOR-WLSYNC-008, 실측 2026-07-20)
- **DDL**: `V1__collector_create_stocks.sql`, `V37__collector_add_delisted_at_to_stocks.sql`, `V38__collector_add_active_watchlist_removed_at_index_to_stocks.sql`

#### daily_ohlcv

종목별 일봉 OHLCV 시계열. 국내/해외 주식, ETF, 업종지수를 `stocks.asset_type`으로 구분하여 단일 테이블에 통합한다.

- **지수 저장 (SPEC-COLLECTOR-BATCH-003 실측 2026-06-14)**: 업종/종합지수는 `asset_type=INDEX`로 저장한다. 국내 종합지수는 `market=KRX`(코스피 `0001`, 코스닥 `1001`), 해외 지수는 `market=US`(예: `SPX`, `COMP`, `.DJI`)로 watchlist sync가 등록한다(`KisMarketResolver` "U"→KRX·"N"→US, `StockAssetTypeClassifier` KRX/US→INDEX). 지수 OHLCV는 **U 전용 API `inquire-daily-indexchartprice`(FHKUP03500100)** 로만 수집한다(주식 일봉 J API는 지수코드에 빈 `output2` 반환 — §3.2 주1). per-stock 일봉/수급 배치는 `asset_type IN (STOCK, ETF)`로 대상을 한정하여 INDEX를 제외한다(§3.2 주2).
- **주요 컬럼**: `stock_id`(FK → stocks), `trade_date`, 가격 4종(`DECIMAL(18,4)`), `volume`, `trading_value`
- **유니크 키**: `(stock_id, trade_date)` — 종목당 일별 1건 보장
- **인덱스**: `trade_date` 단독 — 특정 날짜의 전체 종목 cross-section 조회 최적화 (수익률 랭킹·시장 폭 지표 등 cross-sectional 피처 계산, 수집 데이터 품질 검증). `(stock_id, trade_date)` 유니크 키는 leading column이 `stock_id`이므로 날짜 단독 조건 커버 불가 ([ADR-019](ADR/ADR-019-timeseries-trade-date-index-strategy.md))
- **설계 결정**: 가격 컬럼 `DECIMAL(18,4)` — 미국 주식 소수점 이하 가격과 한국 고가 종목(수십만 원대) 모두 커버. `volume`/`trading_value`는 `BIGINT DEFAULT 0` — 거래 정지일에도 레코드 존재 허용
- **설계 결정**: `daily_ohlcv`는 원주가(unadjusted)를 저장한다 — 기업 이벤트로 소급 변경되지 않는 불변 데이터로 시계열 불변성을 확보하고, 배당락·주식분할 조정은 분석 시점에 `corporate_events` 기반으로 계산한다 ([ADR-025](ADR/ADR-025-daily-ohlcv-raw-price-storage.md))
- **DDL**: `V2__collector_create_daily_ohlcv.sql`

#### market_indicators

환율(USDKRW), VIX 등 시장 지표의 일봉 OHLC 시계열. 주식과 수집 소스·변환 로직이 달라 `daily_ohlcv`와 분리한다.

- **주요 컬럼**: `indicator_code`(지표 코드, Java ENUM → VARCHAR 저장), `trade_date`, OHLC 4종(`DECIMAL(20,4)`), `source`(데이터 소스)
- **유니크 키**: `(indicator_code, trade_date)` — 지표당 일별 1건 보장
- **인덱스**: `trade_date` 단독 — 특정 날짜의 전체 시장 지표 cross-section 조회 최적화. `indicator_code`가 선행 컬럼인 유니크 키로는 날짜 단독 조건 커버 불가
- **설계 결정**: `stocks`와 FK 관계 없음 — 지표는 종목이 아닌 독립 엔티티. `source` 컬럼으로 Fallback 체인(3.4절)의 어느 소스에서 수집했는지 추적. Volume 미포함 — 환율/VIX 특성상 거래량 개념 없음 (OHLCV가 아닌 OHLC). `open_value`/`high_value`/`low_value` nullable — 일부 지표(VIX 등)는 소스에 따라 종가만 제공되는 경우가 있어 OHLC 전체 보장 불가
- **DDL**: `V3__collector_create_market_indicators.sql`

#### investor_trend

종목별 투자자 매매동향 시계열. 외국인·기관·개인의 순매수 수량과 금액을 기록한다.

- **주요 컬럼**: `stock_id`(FK → stocks), `trade_date`, 투자자별 순매수 수량/금액 6종, `total_volume`, `total_trading_value`
- **유니크 키**: `(stock_id, trade_date)` — 종목당 일별 1건 보장
- **설계 결정**: `daily_ohlcv`와 동일한 `(stock_id, trade_date)` 유니크 키 패턴. `trade_date` 단독 인덱스 불필요 — 관심 종목 한정 소규모 데이터(~160건/일)로 날짜 단독 조건 조회 시에도 스캔 비용 미미. 모든 수치 컬럼 `BIGINT DEFAULT 0` — 순매수 0은 유효한 값 (매수/매도 균형)
- **DDL**: `V4__collector_create_investor_trend.sql`

**백필 메타데이터** — `backfill_status` 별도 테이블로 통합 관리:
- 종목/시장지표/해외선물/거시경제 모든 유형을 (대상 유형, 대상 코드, 데이터 테이블) 복합 키로 하나의 테이블에서 관리
- 데이터 테이블별 독립적으로 완료 상태·마지막 수집 날짜를 추적 (부분 완료 표현 가능)
- 상세 DDL(컬럼, 인덱스, 제약조건)은 Phase 1 구현 시 확정 (3.9절 참조)

**파티셔닝 검토**:
- 현재 예상 데이터 규모(관심 종목 수 × 1건/일 × 250일)에서는 인덱스 최적화로 충분
- [TBD] 연간 1,000만 건 초과 시 timestamp 기준 Range Partitioning 검토 (파티셔닝 단위는 실측 후 결정)

### 4.2 Phase 1 — Priority 2 테이블

#### credit_balance

종목별 신용잔고 일별 추이. 융자(loan)와 대주(lend) 신규/상환/잔고 수량·금액 및 비율을 기록한다.

- **주요 컬럼**: `stock_id`(FK → stocks), `trade_date`, 융자 4종(신규/상환/잔고 수량·금액), `loan_balance_rate`, `loan_supply_rate`, 대주 4종(신규/상환/잔고 수량·금액), `lend_balance_rate`, `lend_supply_rate`
- **유니크 키**: `(stock_id, trade_date)` — 종목당 일별 1건 보장
- **설계 결정**: 금액 단위 만원(`BIGINT`) — KIS API 응답 단위 그대로 저장. 비율 컬럼 `DECIMAL(7,4)` — 퍼센트 소수점 4자리까지 표현. `trade_date` 단독 인덱스 불필요 — 관심 종목 한정 소규모 데이터(~160건/일)로 날짜 단독 조건 조회 시에도 스캔 비용 미미
- **DDL**: `V5__collector_create_credit_balance.sql`

#### short_sale_domestic

국내 공매도 일별 추이. KIS API에서 수집하며 당일·누적 공매도 수량·금액 및 비중을 기록한다.

- **주요 컬럼**: `stock_id`(FK → stocks), `trade_date`, `short_sell_qty`, `short_sell_vol_rate`, `short_sell_amt`, `short_sell_amt_rate`, 누적 수량/금액 및 비중 4종
- **유니크 키**: `(stock_id, trade_date)` — 종목당 일별 1건 보장
- **설계 결정**: 국내(`short_sale_domestic`)와 해외(`short_sale_overseas`)를 분리 — 수집 소스가 달라(국내: KIS API, 해외: FINRA Daily Short Volume + Short Interest 두 소스 병합) 컬럼 구조가 상이하므로 단일 테이블로 통합 불가. 비율 컬럼 `DECIMAL(7,4)` — KIS API 응답 정밀도 유지. `trade_date` 단독 인덱스 추가 — 국내 전체 종목 수집 시 예상 규모(~2,700종목 × 250일 × 5년 ≈ 3.5M 행)는 애초 NAS 환경(8GB RAM 당시) 버퍼풀 상시 상주가 어려울 것으로 우려되어 날짜 범위 쿼리 최적화가 필요했던 설계다. NAS RAM 32GB 업그레이드(#119, 2026-07-25) 이후 InnoDB 버퍼풀을 1G로 상향했고, DB 전체 크기가 534MB(2026-07-26 실측)로 버퍼풀이 전체 DB를 여유 있게 상회하므로 이 우려는 해소되었다 — 다만 인덱스 자체는 유효한 설계이므로 유지
- **DDL**: `V6__collector_create_short_sale_domestic.sql`

#### short_sale_overseas

미국 공매도 일별 (FINRA Daily Short Volume + Short Interest 병합). 일별 공매도 거래량과 반월(월 2회) 발표 공매도 잔고를 단일 레코드에 통합한다.

- **주요 컬럼**: `stock_id`(FK → stocks), `trade_date`, `short_volume`, `total_volume`, `short_interest`(LOCF 확장), `float_shares`, `si_pct_float`(LOCF 확장), `short_interest_date`(LOCF 기준점), `daily_collected_at`, `interest_collected_at`
- **유니크 키**: `(stock_id, trade_date)` — 종목당 일별 1건 보장
- **설계 결정**: `short_interest`/`float_shares`/`si_pct_float`은 FINRA Short Interest가 반월(월 2회) 발표 데이터이므로 일별로 LOCF(Last Observation Carried Forward)로 채워 저장 — 분석 시 날짜 조인 없이 바로 활용 가능. `short_interest_date`로 실제 발표일 추적 가능. 두 소스 수집 시점을 각각 `daily_collected_at`/`interest_collected_at`으로 분리 기록. 두 소스 병합을 위해 INSERT ON DUPLICATE KEY UPDATE(UPSERT) 사용 — 시계열 테이블의 INSERT IGNORE 원칙 예외, [ADR-017](ADR/ADR-017-short-sale-table-split.md) 참조. UPSERT UPDATE SET 절은 수집 소스별 전용 컬럼만 갱신해야 한다 — FINRA Daily 수집 시 `short_volume`, `total_volume`, `daily_collected_at`만, FINRA Short Interest 수집 시 `short_interest`, `float_shares`, `si_pct_float`, `short_interest_date`, `interest_collected_at`만 SET 대상으로 지정하여 다른 소스의 컬럼을 NULL로 덮어쓰지 않는다. `trade_date` 단독 인덱스 추가 — FINRA 데이터는 미국 전체 상장 종목 대상으로 `short_sale_domestic`과 동등 이상의 규모 예상. 날짜 범위 cross-section 쿼리 최적화
- **DDL**: `V7__collector_create_short_sale_overseas.sql`

#### macro_indicators

거시경제 지표 시계열. ECOS(한국은행), FRED(미국 연준), KIS 금리/증시자금 데이터를 지표 코드 + 날짜 + 값 구조로 저장한다.

- **주요 컬럼**: `indicator_code`(지표 코드, VARCHAR), `source`(KIS/ECOS/FRED, Java ENUM → VARCHAR 저장), `trade_date`, `value`(`DECIMAL(18,8)`)
- **유니크 키**: `(indicator_code, trade_date)` — 지표당 일별 1건 보장
- **인덱스**: `trade_date` 단독 — 특정 날짜의 전체 거시지표 cross-section 조회 최적화
- **설계 결정**: `indicator_code`를 String으로 설계 — ECOS/FRED/KIS 등 외부 소스 지표가 동적으로 추가되므로 enum으로 고정하면 코드 변경 없이 지표 추가 불가. `source`는 `MacroSource` enum(KIS/ECOS/FRED)으로 고정 — PRD에서 수집 대상 소스가 이 3개로 확정되어 있으며, 새 소스 추가는 수집 로직 구현을 수반하는 의도적 코드 변경 사항이다. `stocks`와 FK 관계 없음 — 거시지표는 종목과 독립된 엔티티
- **DDL**: `V8__collector_create_macro_indicators.sql`

### 4.3 Phase 1 — Priority 3 테이블

#### domestic_news_headlines

KIS 종합시황공시 국내 뉴스 제목 시계열. 뉴스 피처 계산(7.5절)의 원시 데이터로 사용된다. (V9에서 `news_headlines`로 생성, V26에서 해외 대칭 명명을 위해 `domestic_news_headlines`로 RENAME — SPEC-COLLECTOR-OVERSEAS-ETC-001)

- **주요 컬럼**: `serial_no`(내용 조회용 일련번호), `published_at`, `provider_code`, `title`, `category_code`, `source`, `stock_code1`~`stock_code5`(관련 종목코드)
- **유니크 키**: `serial_no` (제약명 `uk_domestic_news_headlines_serial`) — KIS API 응답의 고유 식별자
- **인덱스**: `idx_domestic_news_headlines_published_at` — 시간 범위 조회 최적화
- **설계 결정**: `stock_code1`~`stock_code5` 비정규화 구조 — KIS news-title 응답은 관련 종목코드를 `iscd1`~`iscd10`(10개) 및 종목명 `kor_isnm1`~`kor_isnm10`으로 반환하나(SPEC-COLLECTOR-BATCH-003 v0.5.0 실측 2026-06-15 — 이전 "정확히 5개 고정 제공" 기술은 사실 오류로 정정), 뉴스 피처(종목별 카운트) 목적상 상위 5개로 충분하다고 판단하여 **상위 5개(`stock_code1`~`stock_code5`)만 비정규화 저장**한다(`iscd6`~`iscd10` 및 종목명은 미저장 — 종목명은 `stocks` 마스터로 대체). 별도 관계 테이블 없이 비정규화 저장. `stocks` FK 없음 — 종목코드가 `stocks` 마스터에 없는 경우도 있어 참조 무결성 강제 불가
- **DDL**: `V9__collector_create_news_headlines.sql`(생성) → `V26__collector_rename_news_headlines_to_domestic.sql`(RENAME)

#### overseas_news_headlines

KIS 해외뉴스종합제목(TR HHPSTH60100C1, `NATION_CD=US`) 시계열. 미국 종목 뉴스 피처용. 국내와 키 필드·종목 구조가 달라 별도 테이블로 분리한다(SPEC-COLLECTOR-OVERSEAS-ETC-001).

- **주요 컬럼**: `news_key`(KIS 고유 키), `published_at`(`data_dt`+`data_tm`), `info_gb`, `class_cd`, `class_name`, `source`, `nation_cd`, `exchange_cd`, `symbol`, `symbol_name`, `title`
- **유니크 키**: `news_key` — 페이징 경계 inclusive 중복을 `INSERT IGNORE`로 멱등 흡수
- **인덱스**: `idx_overseas_news_headlines_published_at` — 시간 범위 조회 최적화
- **설계 결정**: 페이징 커서는 `DATA_DT`/`DATA_TM`(직전 응답 마지막 행 주입, `CTS` 무효 — T0 실측). 거시·원자재 뉴스는 `symbol`/`symbol_name`/`exchange_cd` 빈 문자열 정상 저장
- **DDL**: `V27__collector_create_overseas_news_headlines.sql`

#### analyst_estimates

종목별 투자의견 (KIS 국내주식종목투자의견). 회원사(증권사)별 투자의견, 목표가, 괴리도를 기록한다.

- **주요 컬럼**: `stock_id`(FK → stocks), `trade_date`, `institution_name`(회원사명), `opinion`, `opinion_code`, `prev_opinion`, `prev_opinion_code`, `target_price`, `prev_close`, 괴리도/괴리율 4종
- **유니크 키**: `(stock_id, trade_date, institution_name)` — 종목·날짜·회원사 조합으로 1건 보장
- **설계 결정**: `institution_name`을 유니크 키 구성 요소로 포함 — 동일 종목·날짜에 복수 증권사 의견이 존재. `institution_name DEFAULT ''` — KIS API 응답에서 회원사명이 빈 문자열로 올 수 있어 NOT NULL 보장 처리
- **DDL**: `V10__collector_create_analyst_estimates.sql`

#### etf_metadata

ETF 전용 메타데이터. 중복 ETF 대표 선정에 필요한 그룹화 키 정보를 stocks 테이블과 분리하여 저장한다.

- **주요 컬럼**: `stock_id`(FK → stocks, UNIQUE — 1:1 관계 보증), `underlying_index_code`(기초지수 코드, KIS API `etf_trgt_nmix_bstp_code`), `leverage`(배수 TINYINT DEFAULT 1 — 1=일반·2=2배·3=3배), `inverse`(인버스 여부 BOOLEAN DEFAULT FALSE), `hedged`(환헤지 여부 BOOLEAN DEFAULT FALSE)
- **유니크 키**: `stock_id` — 1:1 관계 DB 수준 보증
- **설계 결정**: stocks 테이블에 nullable 컬럼을 추가하지 않고 별도 테이블로 분리 — ETF 전용 속성이 STOCK/INDEX 행에 NULL로 남으면 ML 파이프라인에서 NULL 임퓨테이션 오염(예: etf_leverage NULL → 레버리지 1배 혼동) 위험이 있고, CHECK 제약으로는 "ETF 행에서 ETF 컬럼 누락"을 방어할 수 없음. underlying_index_code는 실제 기초지수 단위로 세분화 여부를 1-5 구현 초기에 샘플 API 호출로 검증 예정. 향후 운용사명, 보수율 등 ETF 전용 피처 컬럼 추가 예정
- **DDL**: `V15__collector_create_etf_metadata.sql`

#### stock_grades

종목 등급 (A/B/C/F). 분석 엔진이 산정한 현재 등급을 저장한다.

- **주요 컬럼**: `stock_id`(FK → stocks), `grade`(A/B/C/F), `graded_at`(등급 산정 일시)
- **유니크 키**: `stock_id` — 종목당 현재 등급 1건만 유지
- **설계 결정**: 종목당 1건 유지(UPDATE 방식) — 등급 이력이 아닌 현재 상태 관리. 등급 변경 이력이 필요해지면 별도 이력 테이블 추가 검토
- **DDL**: `V11__collector_create_stock_grades.sql`

#### etf_representative_history

중복 ETF 대표 교체 이력. 같은 기초지수를 추종하는 ETF 그룹에서 대표가 바뀔 때마다 한 행을 추가한다. analyzer의 모델 재학습 트리거 소스로 활용된다.

- **주요 컬럼**:
  - `group_key` VARCHAR(200) — `{거래소}:{기초지수코드}:{배수}:{방향}:{환헤지여부}` 형태의 5튜플 직렬화 값. ETF 그룹 식별자
  - `stock_id` BIGINT — 신규 대표 종목의 `stocks.id` FK
  - `prev_stock_id` BIGINT NULL — 이전 대표 종목의 `stocks.id` FK. 최초 선정 시 NULL
  - `effective_from` DATETIME — 이 대표가 유효해진 시각 (주간 재계산 실행 시각)
- **인덱스**: `(group_key, effective_from DESC)` — 그룹별 최신 대표 조회 최적화
- **설계 결정**: append-only 이력 테이블. UPDATE 없음 — 교체 시 신규 행 INSERT만. `effective_to` 컬럼 없이 `effective_from` 기준 최신 1건을 현재 대표로 사용 (컬럼 수 최소화)
- **DDL**: `V16__collector_create_etf_representative_history.sql`

#### corporate_events

기업 이벤트 통합 테이블. 배당/증자/분할/어닝 등을 `event_type` ENUM으로 구분하여 단일 테이블에 저장한다.

- **주요 컬럼**: `stock_id`(FK → stocks), `event_type`(DIVIDEND/RIGHTS_ISSUE/SPLIT/EARNINGS, Java ENUM → VARCHAR 저장), `event_date`(기준일), `event_subtype`, `pay_date`, `stock_pay_date`, `odd_pay_date`, `ex_dividend_date`, `cash_amount`, `cash_rate`, `stock_rate`, `face_value`, `stock_kind`, `high_dividend_flag`
- **유니크 키**: `(stock_id, event_type, event_date)` — 종목·이벤트유형·기준일 조합으로 1건 보장
- **설계 결정**: 수집 대상은 DIVIDEND(국내 배당 + 해외 현금배당) — 테이블 구조는 RIGHTS_ISSUE/SPLIT/EARNINGS 확장을 고려해 설계. 배당 외 이벤트 유형의 컬럼은 해당 이벤트 수집 시 활용. `ex_dividend_date`(배당락일, V25 nullable 추가 — SPEC-COLLECTOR-OVERSEAS-ETC-001)는 해외 현금배당의 `div_lock_dt` 매핑용이며 **국내 배당 행은 NULL**(국내 배당 수집은 배당락일 미채움 — analyzer 배당락 조정 시 비대칭 인지 필요). 해외 비현금배당(증자·상폐)은 확정 소비처 생길 때 후속 SPEC
- **후속 우선순위** (소비처 조사 2026-06-16): SPLIT은 가격조정(배당락·분할, §store-raw-adjust-on-read) 선행 데이터로 우선 — KIS 국내 SPLIT API discovery 선행. RIGHTS_ISSUE(증자)는 확정 소비처 부재(가격조정 입력은 배당락·분할만 명시, analyzer 미구현)로 수집 보류 — analyzer 설계 후 재판단
- **DDL**: `V12__collector_create_corporate_events.sql`

#### futures_daily

해외선물 일봉 (ES, NQ, CL/WTI, VX). 개별 계약 코드와 연속선물을 동일 테이블에서 관리하며 미결제약정 컬럼을 포함한다.

- **주요 컬럼**: `series_code`(선물 시리즈 코드, 예: ES/NQ/CL/VX), `contract_code`(개별 계약 코드 또는 `CONTINUOUS`), `exchange_code`, `trade_date`, OHLC 4종(`DECIMAL(18,6)`), `volume`, `open_interest`
- **유니크 키**: `(series_code, contract_code, trade_date)` — 시리즈·계약·날짜 조합으로 1건 보장
- **설계 결정**: `stocks` FK 없음 — 연속선물의 `series_code`(예: ES, NQ)가 종목 마스터와 무관한 독립 식별자. `daily_ohlcv`와 분리 — 미결제약정(`open_interest`) 등 선물 전용 컬럼과 만기 롤오버 처리가 필요해 주식과 통합 불가
- **DDL**: `V13__collector_create_futures_daily.sql`

#### financials

종목별 재무비율 (KIS 국내주식재무비율). 원시 재무제표 수치가 아닌 재무비율 중심으로 저장한다.

- **주요 컬럼**: `stock_id`(FK → stocks), `period_type`(ANNUAL/QUARTERLY, Java ENUM → VARCHAR 저장), `period_date`(결산년월, YYYY-MM-01), 성장률 3종(`revenue_growth`, `operating_profit_growth`, `net_income_growth`), `roe`, `eps`, `sps`, `bps`, `retention_rate`, `debt_ratio`
- **유니크 키**: `(stock_id, period_type, period_date)` — 종목·기간유형·결산월 조합으로 1건 보장
- **설계 결정**: 원시 재무제표가 아닌 재무비율(EPS, BPS, ROE 등) 중심 설계 — ML 피처로 직접 활용 가능한 정규화된 수치 저장. `period_date`를 해당 월의 1일(YYYY-MM-01)로 통일 — DATE 타입으로 인덱싱 최적화
- **DDL**: `V14__collector_create_financials.sql`

---

## 5. Redis 설계

### 키 네이밍 컨벤션

> 근거: [ADR-014](ADR/ADR-014-redis-key-naming-convention.md)

- **세그먼트 구분**: 콜론(`:`) — `{namespace}:{key}` 형태
- **복합 단어 내부**: 언더스코어(`_`) — `safe_mode`, `tick_price` 등

신규 키 추가 시 아래 패턴을 따른다:

| 예시 키 | 설명 |
|---------|------|
| `cache:kis:token:{계좌별칭}` | KIS API 토큰 캐시 |
| `stream:tick:domestic` | 실시간 틱 스트림 |
| `stream:signal:domestic` | ML 시그널 스트림 |
| `metric:collect:miss:{날짜}` | 수집 누락 건수 메트릭 |
| `safe_mode:collector:token:{계좌별칭}` | 안전 모드 상태 플래그 |

**접근 보안**:
- ACL 기반 인증 (`aclfile /etc/redis/users.acl`). `requirepass`·`rename-command` 사용 안 함 (deprecated)
  - `default` 유저 비활성화, 명시적 인증 강제
  - `admin`: 전체 권한 (`+@all`) — healthcheck·유지보수 전용
  - `appuser`: `+@all -@dangerous` — 애플리케이션 서비스 전용. `KEYS`, `DEBUG`, `FLUSHALL`, `FLUSHDB`, `CONFIG`, `SHUTDOWN`, `INFO` 등 차단. Spring Boot 기본 `RedisHealthIndicator`가 `INFO`를 사용하여 NOPERM 에러가 발생하므로, `PING` 기반 커스텀 HealthIndicator로 대체 (→ [ADR-015](ADR/ADR-015-redis-health-indicator-ping-based.md))
- 포트(6379) 호스트 바인딩 금지 — Docker 내부 네트워크에서만 접근 (`expose`만 사용, `ports` 미사용)

**영속성**:
- AOF 활성화 (`appendonly yes`, `appendfsync everysec`). Consumer Group 메타데이터(PEL) 보존을 위해 필수
- AOF rewrite: `auto-aof-rewrite-percentage 100` (2배 증가 시 rewrite), `auto-aof-rewrite-min-size 64mb` (Redis 기본값 유지)
- RDB 비활성화 (`save ""`) — AOF와 중복 저장 방지
- 틱 스트림(`stream:tick:*`)은 실시간 소비 후 폐기해도 무방한 데이터이나, Redis는 키별 AOF 제외를 지원하지 않으므로 MAXLEN으로 메모리 상한을 제어하여 AOF 부담을 최소화한다

### 5.1 Redis Streams (서비스 간 이벤트 버스)

| Stream 이름 | 발행자 | 구독자 | 메시지 내용 |
|------------|--------|--------|------------|
| `stream:tick:domestic` | collector | notifier (타이밍 평가) | 국내 실시간 체결/호가 틱 (엔트리 4필드 `symbol`·`trId`·`data`·`trace_id` — 아래 틱 엔트리 계약 참조) |
| `stream:tick:overseas` | collector | notifier (타이밍 평가) | 해외 실시간 체결/호가 틱 (엔트리 4필드 `symbol`·`trId`·`data`·`trace_id` — 아래 틱 엔트리 계약 참조) |
| `stream:daily:complete` | collector | analyzer | 일봉 수집 완료 이벤트 (`market`: `domestic`/`overseas`, 완전성 메타 `attempted`/`succeeded`/`skipped` 종목 수 — SPEC-COLLECTOR-BATCH-001 REQ-BATCH-042) |
| `stream:signal:domestic` | analyzer | notifier | 국내 매매 신호 (`symbol`, `horizon`, `trade_date`, `trace_id`, 등급, `score`, confidence 필드 포함 — analyzer 설계 [G-1] 2026-07-03, `score` 추가 2026-07-05 [ADR-033](ADR/ADR-033-analyzer-continuous-score-price-bands.md)) |
| `stream:signal:overseas` | analyzer | notifier | 해외 매매 신호 (`symbol`, `horizon`, `trade_date`, `trace_id`, 등급, `score`, confidence 필드 포함 — analyzer 설계 [G-1] 2026-07-03, `score` 추가 2026-07-05 [ADR-033](ADR/ADR-033-analyzer-continuous-score-price-bands.md)) |
| `stream:alert` | notifier | trader (Phase 4) | 발송 완료 알림 이벤트 (`tier` 필드 포함) |

**`stream:signal:*` 메시지 필드 (analyzer 설계 2026-07-03 확정, 2026-07-05 `score` 추가)**: 종목당 시간대(단기 D20/중기 D60, 6.1절) 신호가 각각 발행되므로 `horizon`(`D20`|`D60`)으로 구분한다. `trade_date`는 신호의 기준 일봉 날짜(조인 키), `trace_id`는 `stream:daily:complete` 수신부터 신호 발행까지 관통하는 추적 ID다. `score`는 앙상블 기대수익률(소수 표기, 예: `0.043` = +4.3%)이며 등급은 score에 6.1절 경계를 적용한 파생값이다([ADR-033](ADR/ADR-033-analyzer-continuous-score-price-bands.md)) — notifier는 알림 본문에 등급과 함께 score(y%)·confidence를 표기한다(8.5절). notifier의 horizon별 필터 처리 방침은 horizon 완전 독립으로 확정(notifier 설계 [D-7], 2026-07-05 — 8.1절 필터 키 참조).

**`stream:tick:*` 엔트리 계약 (실물 대조 확정 — [SPEC-NOTIFIER-CONSUMER-001](../../.moai/specs/SPEC-NOTIFIER-CONSUMER-001/spec.md) §2.4·§4.1)**: `KisTickPublisher.publish()`는 엔트리에 정확히 4개 필드만 넣으며 값은 전부 문자열이다 — `symbol`(구독 tr_key), `trId`(KIS 실시간 트랜잭션 ID), `data`(`^` 구분 원시 페이로드), `trace_id`(collector 발급 추적 ID). KIS Type A 프레임의 배치 건수(`count`)는 엔트리에 실리지 않으므로 소비자는 배치 건수를 엔트리 필드에서 읽을 수 없고, `data` 자체가 동일 구조 레코드 N건이 연속 배치된 형태일 수 있다. 1건당 필드 수는 `trId`별로 다르다 — `H0STCNT0`(국내 체결) 46, `H0STASP0`(국내 호가) 62, `HDFSCNT0`(해외 체결) 26, `HDFSASP0`(해외 호가) 71 (`api-specs/kis/ws-01`~`ws-04`, 2026-06-23/24 실측). 해외 레코드의 정규 종목 심볼은 `[1]` `SYMB`(`AAPL`)를 그대로 쓴다 — `symbol` 필드의 tr_key(`DNASAAPL`)를 문자열 절단하는 휴리스틱을 쓰지 않는다. 해외 체결 `[2]` `ZDIV`는 가격 필드의 소수점 **자리수** 메타데이터이며 배율 지수가 아니다 — `LAST`는 이미 `ZDIV` 자리수로 소수점이 찍힌 상태로 도착하므로(`ws-03` 실측 `ZDIV=4`, `LAST=298.4700`) `10^±ZDIV` 연산은 이중 스케일링이 된다.

**Consumer Group 전략**:
- 각 서비스는 Consumer Group으로 구독 (ACK 기반 메시지 처리 보장)
- 그룹 이름: 구독 서비스명 (예: `notifier`, `analyzer`, `trader`)
- Consumer 이름: `{서비스명}-{스트림역할}` (예: `notifier-signal-domestic`). 키 구분자(`:`)와 의도적으로 구분
- 그룹 생성: 구독 서비스 시작 시 `XGROUP CREATE {stream} {group} $ MKSTREAM` 자동 생성. 이미 존재하면 `BUSYGROUP` 예외 무시
- 초기 오프셋 `$` 정책: 최초 등록 시점 이후 메시지만 수신. 이전 Phase에서 쌓인 과거 메시지 재처리를 방지한다. 재시작 시에는 Redis가 마지막 ACK 위치를 기억하므로 중단 지점부터 이어서 처리

**운영 정책**:
- `MAXLEN` 상한 (Stream별, 환경 변수로 외부화):

| Stream | MAXLEN | trimming | 비고 |
|--------|--------|----------|------|
| `stream:tick:domestic` | 5,000 | `~` (approximate) | Phase 3 이후 Consumer lag 관측 후 재검토 |
| `stream:tick:overseas` | 5,000 | `~` (approximate) | Phase 3 이후 Consumer lag 관측 후 재검토 |
| `stream:daily:complete` | 100 | 정확 | |
| `stream:signal:domestic` | 500 | `~` (approximate) | 종목 수 증가 시 상향 |
| `stream:signal:overseas` | 500 | `~` (approximate) | 종목 수 증가 시 상향 |
| `stream:alert` | 500 | `~` (approximate) | 단일 스트림, `tier` 필드로 구분 |
| `stream:dlq:{stream명}` | 500 | 정확 | 수동 확인 전 보존 필수 |

- Phase 1~2 Consumer 부재 참고: `stream:tick:*`의 Consumer(notifier)는 Phase 3에서 구현한다 — 소비 계층(Consumer Group·ACK·재소유·DLQ·페이로드 파싱)은 [SPEC-NOTIFIER-CONSUMER-001](../../.moai/specs/SPEC-NOTIFIER-CONSUMER-001/spec.md) 소관이고, 소비한 틱으로 타이밍을 판정하는 필터 로직은 후속 NOTIFIER-FILTER-001 소관이다. Phase 1~2 동안 Consumer Group 없이 발행만 수행하며, MAXLEN으로 메모리 상한을 제어한다. Phase 1 목적은 WebSocket → Redis Streams 경로 검증이며, 5,000건(약 100초치 버퍼)으로 충분하다.
- Pending 메시지 재처리: 30초 이상 ACK 없는 메시지를 자신에게 재할당한다. 서비스 시작 시 1회가 아니라 **소비 라운드마다** `XPENDING` 판독 → 재소유 → 신규 메시지(`>`) 읽기 순으로 수행한다 — `XPENDING`을 먼저 읽는 이유는 재소유 명령 자체가 재전달 횟수를 1 증가시켜, 이후에 읽으면 DLQ 임계 판정이 한 칸씩 밀리기 때문이다. 재소유 명령은 클라이언트가 노출하는 것을 쓴다: analyzer는 `XAUTOCLAIM`(`orchestration/consumer.py`), notifier는 Spring Data Redis 3.5 `StreamOperations`가 `XAUTOCLAIM`을 노출하지 않아 `XPENDING`으로 얻은 ID로 명시 ID `XCLAIM`을 건다(의미론적 동등 — `StreamConsumerWorker`)
- Dead-letter 처리: 재처리 3회 초과 시 별도 `stream:dlq:{stream명}`으로 이동한다. **이관 시 알림 채널로 직접 발송하지 않는다** — 이관 사실은 `trace_id`를 포함한 구조화 WARN 로그로만 남기고, 사람에게 도달하는 경로는 메트릭 노출 + vmalert 룰로 일원화한다(시스템 알림 vmalert/CD 일원화 방침과 정합). notifier 쪽 메트릭·vmalert 룰은 후속 NOTIFIER-OBSV-001 소관으로 아직 미구축이다(2026-09-21 기준 `config/vmalert/rules.yml`에 DLQ 룰 없음)

**중복 방지 전략**:
- MySQL 저장 시 Unique Key (종목코드 + 타임스탬프)로 중복 INSERT 방지 (`INSERT IGNORE` 또는 `ON DUPLICATE KEY`)
- REST 배치 수집 시 동일 타임스탬프 데이터가 중복 수집될 수 있으므로, DB 레벨에서 멱등성 보장

### 5.2 Redis 캐싱

| Key 패턴 | 용도 | TTL |
|----------|------|-----|
| `cache:kis:token:{계좌별칭}` | KIS API Access Token (계좌별) | 만료 시간 기반 |
| `cache:stock:list` | 관심 종목 목록 | 장 시작 후 갱신 시까지 |
| `cache:macro:{지표}` | 거시경제 최신값 | 1일 |

- ~~`cache:grade:{종목코드}` (ML 등급, TTL [TBD])~~ — **폐기 (2026-07-05, [ADR-033](ADR/ADR-033-analyzer-continuous-score-price-bands.md))**: 발행 주체·용도가 미정의 상태였고(notifier 설계 [D-6] 지적), 신호 상태는 notifier가 `filter:signal:*` 키(8.1절)로 관리하며 장중 등급 판정은 `signal_price_bands`(6.6절) 장전 적재로 수행하므로 용도가 없다

### 5.3 Redis 카운터 (Phase 1~2 성능 지표)

| Key 패턴 | 용도 | 리셋 주기 |
|----------|------|-----------|
| `metric:collect:miss:{날짜}` | 수집 누락 건수 | 일별 |
| `metric:fallback:{소스}:{날짜}` | Fallback 전환 횟수 | 일별 |
| `metric:recovery:{서비스}:{날짜}` | 자동 복구 횟수 | 일별 |

### 5.4 Redis 주문 멱등성 (Phase 4)

| Key 패턴 | 용도 | TTL |
|----------|------|-----|
| `lock:callback:{callback_query_id}` | 텔레그램 콜백 중복 처리 방지 | 1분 |
| `idempotency:order:{order_id}` | 주문 실행 멱등성 보장 (UUID v4) | 24시간 |
| `limit:order:daily:{user_id}:{market}:{date}` | 일일 주문 금액 한도 (Hash: `confirmed`, `reserved` 필드) | 다음 개장 시각까지 |

- `limit:order:daily` 키는 9.2절 Safety Limits의 Reserve-Confirm-Cancel Lua 스크립트를 구체화한 것. Hash 구조로 `confirmed`(체결 확정 금액)과 `reserved`(API 호출 중 예약 금액)를 분리 관리
- `{market}`은 `KR`(한국) / `US`(미국)이며, 시장별로 한도와 TTL(다음 개장 시각)을 독립 관리

---

## 6. ML 파이프라인

### 6.1 모델 구조

**모델 수 계산** (2026-07-05 개정, [ADR-033](ADR/ADR-033-analyzer-continuous-score-price-bands.md) — 회귀 전환 + 분위수 보조 모델 추가)

```
포인트(기대수익률) 모델:
  시장 2개 (국내, 해외)
  × 시간대 2개 (단기 20영업일, 중기 60영업일)
  × 알고리즘 2개 (LightGBM + XGBoost)
  = 8개

분위수 보조 모델 (confidence 산출 전용):
  시장 2개 × 시간대 2개 × 분위수 2개 (P10, P90 — LightGBM 전용)
  = 8개

총 16개 풀링 모델
```

- **objective — 회귀(기대수익률), 분류 아님**: 포인트 모델은 예측 기간 종료 시점 수익률을 연속값으로 예측한다(L2 기본. 수익률 분포의 두꺼운 꼬리 대응 — Huber loss 또는 타깃 윈저라이징 — 은 ANALYZER-TRAIN-001에서 백테스트 대조 후 확정). 5클래스 분류를 채택하지 않는 근거는 [ADR-033](ADR/ADR-033-analyzer-continuous-score-price-bands.md): 경계 인접 샘플의 라벨 강제 분리, 같은 구간 내 크기 차이 소실, 순서형 정보 손실, 클래스 불균형
- **분위수 보조 모델**: LightGBM `objective=quantile`(alpha 0.10/0.90). 피처는 포인트 모델과 동일, 하이퍼파라미터는 해당 시장·시간대의 포인트 LGBM 값을 재사용한다(**Optuna 튜닝 비대상** — 월간 튜닝 부담 불변). 용도는 confidence 산출(8.5절) 단 하나이며, 등급·밴드 산출에는 관여하지 않는다

- 풀링 모델: 시장별(국내/해외) A·B등급 전 종목 데이터를 각각 하나의 학습 데이터셋으로 통합. 종목 속성 피처(시가총액, 업종, 베타 등)로 종목을 구분
- 시장 분리 근거: 한국 시장(가격제한폭 ±30%)과 미국 시장(가격제한 없음)의 수익률 분포가 상이하여 동일 레이블 경계 적용 부적합
- 추론 시 종목별 개별 예측 생성 (풀링은 학습 단계, 예측은 종목별)
- [TBD] Phase 2 성능 검증 후 120영업일(~6개월) 모델 추가 검토. 반기 업종 로테이션, 밸류에이션 회귀 포착 목적
- 해외 종목 업종 편중 인지: 현재 해외 관심 종목은 IT 업종 비중이 높다 (약 44%). 대응 전략은 "현재 목록으로 시작 → 업종별 성능 모니터링 → 편향 감지 시 종목 추가"로 한다
- 업종별 성능 모니터링: 업종별 precision/recall을 분리 추적하고, IT 업종 대비 비IT 업종 precision 차이가 15%p 이상이면 편향으로 판단한다. Phase 2 배포 후 30거래일 시점에 첫 리뷰를 수행한다

**학습 타깃과 신호 등급 경계 — 연속 점수 + 이산화 계층** (2026-07-05 개정, [ADR-033](ADR/ADR-033-analyzer-continuous-score-price-bands.md). 종전 표제 "5클래스 레이블 정의")

**학습 타깃(레이블) = 예측 기간(단기 20영업일 / 중기 60영업일) 종료 시점의 실제 수익률 그 자체(연속값)** 다. 종전 5클래스 분류 라벨은 폐기한다 — 수익률을 구간으로 뭉개 학습하면 경계 인접 샘플(+1.9% vs +2.1%)이 노이즈 수준 차이로 정반대 학습 신호가 되고, 같은 구간 내의 큰 차이(+2.1% vs +6.9%)는 구분 불가능해지며, 등급의 순서형 정보를 손실 함수가 반영하지 못한다.

**신호 등급(5클래스)은 모델 출력이 아니라 이산화 계층의 파생값**이다: 앙상블 `score`(기대수익률)에 아래 경계표를 적용해 산출한다. 등급 체계(STRONG_BUY~STRONG_SELL)와 "STRONG = 크게 움직일 것(수익률 크기)" 의미론(ADR-031에서 확정)은 그대로 계승된다 — 바뀌는 것은 크기를 5단계로 뭉개 학습·전달하던 것을 연속값 그대로 학습·저장·전달하고 **표현 단계에서만 자르는** 것이다. 경계값은 시장별(국내/해외)로 독립 설정한다.

**경계표 실측 확정 (2026-09-09, SPEC-ANALYZER-INFER-001 M4, REQ-AIF-080/081/111)** — 종전 합성 데이터 기반 초안표(국내 단기 ±2%/±7%·중기 ±4%/±12%, 해외 단기 ±3%/±8%·중기 ±5%/±15%)는 폐기하고 아래 실측표로 대체한다.

- **입력**: A·B등급 유니버스의 백필 완료 실현 수익률(`label_D20`/`label_D60`, `exclude_reason`이 없는 행만 — LABEL-001 데이터셋 조립 경로 재사용). `data_as_of` = 2026-09-08. 행 수: 국내 D20 263,356 / D60 260,796, 해외 D20 207,721 / D60 205,601
- **목표 등급 비율** (4개 조합 동일 적용, 2026-09 사용자 확정): STRONG_SELL 5% / SELL 20% / HOLD 50% / BUY 20% / STRONG_BUY 5% → 경계 = 누적 5%·25%·75%·95% 분위수
- **산출**: `training/boundaries.py` 분위수 역산(TRAIN-001 REQ-AT-040)을 `python -m analyzer.training.boundaries_cli --cache-dir <path> --data-as-of <date> --feature-code-version <str>`로 1회 실행. 반기 재검토 시 동일 CLI 재실행
- **저장소(값의 SSOT)**: `aaa-analyzer/src/analyzer/inference/grade_boundaries.json` — 추론은 `inference/boundaries_store.py`로 이 파일을 읽기만 하며 기동 시 재계산하지 않는다(REQ-AIF-081). 아래 표는 그 JSON을 소수 둘째 자리(%)로 반올림한 문서용 사본이다

**국내 (가격제한폭 ±30%) — 실측**

| 등급 | 단기 (20영업일) | 중기 (60영업일) |
|------|----------------|----------------|
| STRONG_BUY | ≥ +22.66% | ≥ +44.90% |
| BUY | +7.49% ~ +22.66% | +14.51% ~ +44.90% |
| HOLD | -5.59% ~ +7.49% | -8.71% ~ +14.51% |
| SELL | -15.95% ~ -5.59% | -24.78% ~ -8.71% |
| STRONG_SELL | ≤ -15.95% | ≤ -24.78% |

**해외 (가격제한 없음) — 실측**

| 등급 | 단기 (20영업일) | 중기 (60영업일) |
|------|----------------|----------------|
| STRONG_BUY | ≥ +18.42% | ≥ +37.65% |
| BUY | +6.48% ~ +18.42% | +13.31% ~ +37.65% |
| HOLD | -3.53% ~ +6.48% | -4.77% ~ +13.31% |
| SELL | -13.61% ~ -3.53% | -21.19% ~ -4.77% |
| STRONG_SELL | ≤ -13.61% | ≤ -21.19% |

**초안 대조 결과**: 초안보다 HOLD 폭이 2~3배 넓고 전 구간이 우측(양수)으로 치우친다. 원인은 구조적이다 — (1) 초안은 변동성 기반 대칭 추정이었으나 실측은 HOLD 50% 목표 비율의 25%/75% 분위수라 폭이 넓을 수밖에 없고, (2) 2005~2026 장기 우상향 구간 + **현재** A·B등급 유니버스(생존자 편향)의 실현 수익률 분포는 평균이 양수라 경계 전체가 우측으로 이동한다. 원인이 확인된 구조적 어긋남이므로 채택하되(2026-09-10 사용자 확정), 반기 재검토 항목으로 기록한다: 목표 비율 재조정 여부, 유니버스 생존자 편향 완화(상장폐지·등급 하향 종목 포함 여부).

**마진 δ (`grade_margin_delta`, 잠정값)** — 6.6절 4단계 이원 경계(PROMOTE/DEMOTE)의 히스테리시스 마진. 경계표 확정 **후** 4개 조합 전체의 인접 경계 최소 간격(0.10017 — 해외 D20 SELL/HOLD↔HOLD/BUY 간격)의 10%로 유도해 같은 JSON에 `provisional: true`로 저장한다: **δ = 0.010017 (score 축, ≈1.00%p)**. NOTIFIER-FILTER-001 합동 확정 시 JSON의 이 값만 교체하면 되며 구조 변경은 불요하다(REQ-AIF-111).

**경계의 지위 (2026-07-05 개정, [ADR-033])**: 경계는 학습 라벨 생성 규칙이 아니라 score에 적용하는 **이산화(후처리) 파라미터**다. 따라서 경계 변경에 모델 재학습이 필요 없다(종전 설계에서는 라벨 재생성 + 전체 재학습이 필요했다). 단, 경계 변경은 등급·알림·가격 밴드(6.6절)의 의미를 바꾸므로 남발을 금지한다 — 변경은 사유를 명기한 TECHSPEC 개정과 함께 주기 재검토(반기) 또는 명시적 결정으로만 허용한다(종전 [D-9] "확정 후 고정" 취지 계승, 재학습 강제만 해소).

- 수익률 계산: 레이블 부여일 종가 → 예측 기간 종료일 종가 기준. **가격은 분할+배당 조정(Total Return 방향) 가격 사용 — 배당 미포함 Close-to-Close 아님** (analyzer 설계 [D-5], 2026-07-03 확정. 아래 "조정 종가" 항목 참조)
- 수익률 범위는 시장(국내/해외)별, 시간대(단기/중기)별로 상이할 수 있다
- ~~클래스 불균형 대응: class weight (analyzer 설계 [D-10], 2026-07-04)~~ → **폐지 (2026-07-05, [ADR-033])**: 회귀 전환으로 클래스 개념이 소멸해 불균형 문제 자체가 존재하지 않는다. 대체 쟁점은 수익률 분포의 **두꺼운 꼬리**(극단 샘플의 L2 손실 지배) — Huber loss 또는 타깃 윈저라이징(상하위 1% 클리핑 등)을 ANALYZER-TRAIN-001에서 백테스트 대조 후 확정한다. SMOTE 기각 사유(시계열 합성 샘플의 Walk-Forward 정보 누출 위험)는 기록으로 유지하며, 회귀에서도 합성 샘플류 기법은 동일 사유로 금지
- 수익률 범위 조정 시점: 위 경계 확정 절차([D-9]) 참조
- 조정 기준 원칙: 시장별 클래스 간 균형, 단기/중기별 변동성 차이 반영, 경계값 근처 샘플의 레이블 민감도 검토 (Label Smoothing, 변동성 비례 HOLD 범위 등)
- Strict Causality: 피처는 추론 시점에 실제로 사용 가능한 데이터만 사용한다 (No Look-Ahead Bias)
- **조정 종가**: `daily_ohlcv`는 원주가(unadjusted)를 저장하고, 가격 조정은 analyzer가 `corporate_events` 기반으로 분석 시점에 as-of(point-in-time) 계산한다 (store raw, adjust on read) ([ADR-025](ADR/ADR-025-daily-ohlcv-raw-price-storage.md)). 조정 범위는 **분할(SPLIT `stock_rate` 배율) + 배당(`ex_dividend_date`/`cash_amount` 디플레이터, Total Return 방향)** — analyzer 설계 [D-5]에서 확정(2026-07-03). 배당 조정 데이터 확보([aaa-infra#44](https://github.com/jongtix/aaa-infra/issues/44)·[#70](https://github.com/jongtix/aaa-infra/issues/70)·[#71](https://github.com/jongtix/aaa-infra/issues/71))가 Phase 2 학습 착수 전제조건이다

**앙상블 조합 규칙 (analyzer 설계 [D-11] 2026-07-04 확정 → 2026-07-05 score 축으로 개정, [ADR-033])**

앙상블은 등급이 아니라 **score 축**에서 결합한다. 종전 규칙(방향 일치 시 낮은 강도 채택, 불일치 시 HOLD)의 보수성 취지를 산술로 계승한다:

| 조건 | 앙상블 score |
|------|--------------|
| LightGBM·XGBoost 포인트 score **부호 일치** | `sign × min(\|score_lgbm\|, \|score_xgb\|)` — 크기가 작은 쪽 채택 (종전 "낮은 강도 채택" 계승) |
| 부호 불일치 (한쪽 양수, 한쪽 음수) | `0` (중립 — 등급 파생 시 자동으로 HOLD) |

- 종전 규칙의 3행("한쪽 BUY/SELL + 한쪽 HOLD → HOLD")은 별도 규칙이 불필요해진다 — `min(|·|)`이 HOLD 구간 크기의 score를 채택하므로 등급 파생에서 자동으로 HOLD가 된다 (완충지대 취지 자동 계승)
- **등급 파생은 항상 단일 규칙**: 앙상블 score에 위 경계표 적용. 가격 밴드 스윕(6.6절)도 각 그리드 가격에서 동일한 앙상블·파생 규칙을 적용한다 — 앙상블·등급 파생 로직은 신호와 밴드가 공유한다. 다만 스윕의 가격 파생 피처는 점 신호와 다른 함수로 계산하므로(6.6절 2단계) 두 등급이 같다는 것을 구조만으로 보장하지는 않는다. 이 일치는 계산 변경을 배포하기 전에 수행한 운영 데이터 대조와, 스윕할 때마다 점 신호와 격자 중앙(전일 종가)의 등급을 비교해 다르면 남기는 WARN 로그로 확인한다(SPEC-ANALYZER-INFER-003, 2026-12-29 배포 — 종전 "구조적으로 차단" 서술 정정)
- 개별 모델 점수는 `trading_signals.lgbm_score`/`xgb_score`(DECIMAL)에 보존 — 앙상블 규칙 사후 튜닝·분석용. 종전 `lgbm_signal`/`xgb_signal`(ENUM)을 대체하며 정보량 상위 호환(점수에서 등급은 언제든 재파생 가능)
- confidence 산출은 앙상블 규칙과 분리 — 8.5절(분위수 예측구간 기반) 참조

NAS RAM은 2026-07-25 8GB→32GB로 실제 업그레이드 완료(aaa-infra#119) — 당초 검토하던 "16GB 확장 시 CatBoost 추가 검토"는
확장 규모가 예상보다 커진 것으로 대체되었다. CatBoost 추가는 이제 32GB 예산 내에서 재평가 가능한 상태이며,
8GB에서도 전체 Phase 운영이 가능했던 점(선택 사항 성격)은 유효하다.

### 6.2 학습 인프라

| 역할 | 장비 | 사양 |
|------|------|------|
| 학습 (Training) | MacBook M5 Pro | 18코어, 48GB RAM |
| 추론 (Inference) | UGREEN DXP2800 NAS | Intel N100, 32GB RAM |

**학습 자동화 흐름**

1. analyzer APScheduler cron → WoL(Wake-on-LAN) → MacBook 부팅
   - WoL 실패 시 3회 재시도 → 최종 실패 시 로그 기록 + 오전 8시 알림
2. WoL 후 30초 대기 → SSH 접속 시도 (실패 시 10초 간격 최대 6회 재시도)
3. SSH → MacBook 학습 스크립트 실행
4. MacBook → NAS MySQL 접속(SSH 로컬 포트포워딩 터널 경유, 아래 "MacBook → NAS MySQL 접속 보안" 참조) → 시장별 전 종목(A·B등급) 수년 일봉 + 종목 속성 피처 조회 (시장별 독립 학습 데이터셋 구성) → 피처 계산 결과는 맥북 로컬 parquet에 캐시(학습 1회분 소모품, 키=`features_{시장}_{데이터기준일}_{피처코드버전}.parquet` — analyzer 설계 [D-6], 2026-07-03 확정)
5. 학습 완료 → 모델 파일 NFS/SMB 공유 스토리지에 저장 (버전 보관 정책은 아래 "모델 파일 관리" 참조)
6. SSH 종료 → analyzer가 완료 인지 (exit code로 성공/실패 판별)
7. 학습 완료/실패 Prometheus 메트릭 계측(`prometheus_client`) → vmalert 경보 발송 (analyzer 설계 [D-16], 2026-07-04 확정 — Micrometer는 JVM 라이브러리이며 Python 서비스와 무관. Phase 2 착수 SPEC에서 상세 정의)

- 학습 스크립트 타임아웃: 초기값 주간 재학습 4시간, 월간 Optuna 튜닝 36시간 (운영하며 조정). 초과 시 SSH 세션 강제 종료 + 실패 처리
- 실패 시 처리: 직전 모델 파일 유지 (다음 추론 시 자동 로드). 로그를 남기고, 재시도할 수 있는 실패는 아래 규칙으로 다시 시도한 뒤 **최종 결과만** vmalert로 알린다
- **결과 회수와 재시도** (SPEC-ANALYZER-TRAIN-RECOVERY-001, analyzer v0.27.0)
  - 실행 기록: cron 1회 발화(논리 실행)마다 NAS 쓰기 볼륨 `${AAA_SSD_BASE}/data/analyzer`(컨테이너 `/var/lib/aaa-analyzer`)에 진행 상태를 남긴다. 이 디렉터리는 `init-nas.sh`가 1005:1005 / 750으로 만들고 `--reset-acl` 대상에도 넣는다
  - 완료 기록: 맥북 원격 셸이 시도별 학습 종료코드를 SMB 공유(모델 스테이징 밖 전용 폴더)에 남기고, analyzer는 마운트를 확인한 뒤 SSH로 읽는다
  - 재시작 뒤: 원격이 성공했으면 재학습 없이 남은 후처리만 수행하고, 실행 중이면 기다리며, 실패했거나 흔적이 없으면 재시도를 예약한다. 게이트 결과만 못 받은 주간 실행은 게이트만 다시 실행한다
  - 재시도: 원래 시도 뒤 최대 3회, 직전 실패 확인 시각부터 15분 간격. 주간은 월요일 09:00 KST부터 새 조치를, 월간은 매월 2일 00:00 KST부터 새 재시도를 시작하지 않는다
  - 재시도하지 않는 실패: WoL을 보낸 뒤에도 실패한 SSH 접속(맥북 부재로 판단), 타임아웃
  - 알림: 최종 실패는 기존 `AnalyzerTrainingRunFailed`, 회수·재시도를 거친 성공은 `AnalyzerTrainingRecovered`
  - 알려진 한계: 학습 중 SSH 채널만 끊기면(종료코드 -1) 완료 기록을 보지 않고 재학습할 수 있다(코드 추론). 회수 경로는 운영에서 아직 실행된 적이 없다
- 모델 미갱신 경고: 모델 파일명의 학습일자(`{시장}_{시간대}_{알고리즘}_{학습일자}.txt`)를 파싱하여 마지막 성공 학습 날짜를 추적. 4주 이상 미갱신 시 vmalert 경보 발송
- **MacBook → NAS MySQL 접속 보안** (analyzer 설계 [D-19], 2026-07-04 확정 / 터널 목적지·SSH 계정 2026-07-05 구현 확정): MySQL은 10.3절 원칙("DB/Redis 호스트 바인딩 금지")의 루프백 한정 예외로 `127.0.0.1:3306:3306`에 바인딩되며(컨테이너 IP는 재생성 시 변동 가능해 목적지로 부적합), MacBook은 **SSH 로컬 포트포워딩 터널**로 접속한다 — 신규 네트워크 노출 없음(NAS 자기 자신만 도달 가능).
  - **SSH 계정 — 원안 정정(2026-07-05)**: 원안 "기존 NAS 관리자 SSH 재사용"은 구현 시 기각. NAS sshd는 전역 `AllowTcpForwarding no`(포워딩 전면 차단)이며, 전역 `ForceCommand /etc/ssh/force_command.sh`(UGOS 관리 스크립트)가 admin 그룹 사용자에게 모든 명령을 허용해 관리자 키에는 authorized_keys 키 단위 제한(`command=`)이 실효 불가(전역 ForceCommand가 우선)하다는 것을 실측 확인.
  - **확정 구성 — 터널 전용 비-admin 계정 `db_tunnel`**: nologin 셸 + 비밀번호 `*`(무효 — `passwd -l`의 `!!`는 OpenSSH가 공개키 인증까지 거부하므로 금지) + admin/docker 그룹 미소속. sshd `Match User db_tunnel` 블록으로 이 계정만 `AllowTcpForwarding yes` + `PermitOpen 127.0.0.1:3306`(목적지 서버단 고정) + `PermitTTY no`/`ForceCommand /usr/sbin/nologin`/`PasswordAuthentication no`. authorized_keys 키 옵션 `restrict,port-forwarding,permitopen="127.0.0.1:3306"`(키단 이중 제한). 전용 Ed25519 키(`trainer-tunnel-datagrip`)는 DataGrip/학습 터널에만 사용. 검증 3종 실측 통과(2026-07-05): MySQL 도달 성공 / 셸·명령 거부 / 3306 외 목적지 `administratively prohibited`.
  - **주의**: sshd_config는 UGOS 펌웨어 관리 파일로 보임(force_command.sh 등) — 펌웨어 업데이트 후 `Match User db_tunnel` 블록 존치 확인 필요.
  - 접속 계정은 **`trainer`**(`SELECT ON aaa.* `만, `analyzer` 런타임 계정의 `trading_signals` INSERT 권한과 분리 — 최소 권한 원칙, 4절 계정 명명 컨벤션 준수). host는 브리지 게이트웨이 추정치가 아닌 실측값으로 고정 — `172.20.0.1` 확정(터널 경유 접속의 `information_schema.processlist` 실측, 2026-07-05). SSH 자체는 위 "SSH 보안 최소 조치" 그대로 적용

**SSH 보안 최소 조치** (NAS ↔ MacBook, 동일 LAN 전제):
- **비밀번호 인증은 의도적으로 활성 상태 유지 (`PasswordAuthentication yes`)** — NAS 웹 UI(UGOS)의 터미널 접속 기능이 SSH 비밀번호 인증에 의존하므로 전역 비활성화하지 않는다(2026-07-05 확정, 정정: 과거 "공개키 인증만 허용"은 이 의존성을 검토하지 못한 오기였음). 완화 요인: 22번 포트 미표준(55522) 사용, 공유기에서 외부 미노출(LAN 전용)
- MacBook↔NAS 자동화 흐름(D-19 SSH 터널 등)은 위 전역 설정과 별개로 **개별 계정 단위**에서 공개키 인증만 강제한다(예: `db_tunnel`은 `Match User` 블록에서 `PasswordAuthentication no` 개별 적용 — 6.2절 D-19 참조)
- Ed25519 키 사용 (기존 RSA 4096이면 변경 불필요)
- 키 생성 시 passphrase 설정 (MacBook Keychain 자동 관리)
- `ServerAliveInterval 60` + `ServerAliveCountMax 3` (60초 keepalive, 3회 무응답 시 끊김 감지)
- 네트워크 계층 제한(`ListenAddress` 등)은 미적용: 공개키 인증(자동화 계정) + passphrase + 비표준 포트로 인증 계층이 충분히 방어되며, DHCP 환경에서 IP 고정 시 운영 장애 위험

**모델 파일 관리**:
- 저장 포맷: LightGBM/XGBoost 네이티브 포맷(`.txt`, `.json`, `.ubj`)만 사용. 역직렬화 보안 위험이 있는 포맷 사용 금지
- 저장 경로: NFS/SMB 공유 스토리지 내 `models/{시장}/{시간대}/{알고리즘}/`
- 파일명: `{시장}_{시간대}_{알고리즘}_{학습일자}.txt` (예: `domestic_20d_lgbm_20260301.txt`)
- **버전 보관** (analyzer 설계 [D-14], 2026-07-04 확정): 삭제 없는 이층 보관.
  - **active**(위 경로, 비압축): 최근 **12버전**(주간 재학습 기준 약 3개월) — 추론 Lazy Load·롤백·성능 추이 비교 창
  - **archive**(HDD 별도 경로, 무기한): active에서 밀려난 파일을 학습일자 **월 단위**로 `archive/{YYYY-MM}.tar.zst` 묶음 압축 보관(manifest 동봉, tar 무결성 검증 후 원본 삭제). `trading_signals.model_version`이 무기한 쌓이므로 과거 신호 재현·사후 분석을 위해 모델을 삭제하지 않는다(트리 부스팅 재학습은 완전 재현 비보장). 이동·압축은 학습 파이프라인이 저장 시점에 수행
- 무결성 검증: 학습 완료 시 SHA-256 해시 파일(`.sha256`)을 모델과 함께 저장. 추론 시 모델 로드 전 해시 검증 → 불일치 시 로드 거부 + 직전 모델 유지 + 로그 기록

**모델 로드 전략** (aaa-analyzer):
- Lazy Load: `stream:daily:complete`의 `market` 필드에 따라 해당 시장 8개 모델(포인트 4 + 분위수 보조 4)만 로드 → 추론 → 언로드. 국내/해외 마감 시간이 다르므로 16개 상시 로드 불필요
- 모델 갱신: 재학습 SSH 종료 후 공유 스토리지에 신규 모델 파일 저장. 다음 추론 시점에 최신 모델 자동 로드

**추론 트리거** (2026-07-05 개정, [ADR-033]):
- 장 마감 후 배치: 일봉 수집 완료 이벤트(`stream:daily:complete`) 수신 시, `market` 필드에 해당하는 시장의 모델만 추론 실행 (국내 마감 → 국내 8개 모델, 해외 마감 → 해외 8개 모델)
- 시장별 8개 풀링 모델 × 해당 시장 A·B등급 전 종목 = 모델별 단일 predict 호출로 배치 처리. 이어서 **가격 밴드 스윕(6.6절)** — 종목×그리드 행렬 일괄 predict — 을 같은 배치에서 수행. N100에서 수 분 이내 완료 예상
- 장중 실시간 추론 없음 (Throttling 불필요) — 장중 등급 판정은 사전 계산된 `signal_price_bands`(6.6절)를 notifier가 O(1) 비교로 소비
- 추론 결과: 종목·horizon별 `score`(앙상블 기대수익률) + `p10`/`p90`(LGBM 분위수) + `lgbm_score`/`xgb_score`(개별 포인트) + 파생 등급(5클래스, 6.1절 경계 적용) + confidence(8.5절 산출식) → MySQL `trading_signals` 저장 + `stream:signal:domestic/overseas` 발행 (`symbol`, `score` 필드 포함) + `signal_price_bands` 저장(6.6절)
- **`trading_signals` 컬럼 윤곽** (타입 정밀화·인덱스는 ANALYZER-SCHEMA-001): `stock_id`(FK), `trade_date`, `horizon`(D20/D60), `score`, `p10`, `p90`, `lgbm_score`, `xgb_score`, `signal`(파생 ENUM 5클래스 — 조회 편의용이며 원본은 score), `confidence`, `regime_suppressed`, `model_version`, `created_at`, UNIQUE(stock_id, trade_date, horizon). 종전 윤곽 대비: `lgbm_signal`/`xgb_signal`(ENUM) → `lgbm_score`/`xgb_score`(DECIMAL) 대체, `score`/`p10`/`p90` 신설 (2026-07-05, [ADR-033])

### 6.3 재학습 정책

| 항목 | 정책 |
|------|------|
| 주기 | 주간 (주말) |
| 방식 | 매번 전체 재학습 (증분 학습 아님) |
| 검증 방법 | Walk-Forward Validation (시간순 학습 → 검증 → 테스트, 데이터 리크 방지) |
| 하이퍼파라미터 튜닝 | Optuna (베이지안 최적화) |
| 튜닝 주기 | 월간 (월 1회) |

**Walk-Forward 분할 비율**: 학습 70% / 검증 15% / 테스트 15% (초기 기본값, 파라미터 외부화). Phase 2 실 데이터 기반 수익률 분포 검증 시 최종 조정

**Walk-Forward 상세** (analyzer 설계 [D-13], 2026-07-04 확정):
- **fold 구성**: expanding window(학습 구간을 점진적으로 확장하며 검증 구간을 앞으로 이동). fold 수는 SPEC(ANALYZER-TRAIN-001) 구현 단계에서 학습 시간 실측 후 확정(타임아웃 4시간 내)
- **purge gap 필수 적용**: 레이블이 예측 기간(단기 20영업일/중기 60영업일, 6.1절) 종료 시점의 미래 수익률을 참조하므로, 학습/검증 경계에서 **horizon 길이만큼**(D20=20영업일, D60=60영업일) 샘플을 제외한다. 미적용 시 학습 구간 마지막 샘플의 레이블이 검증 구간 가격을 포함하는 데이터 리크가 발생한다

### 6.4 성능 모니터링

| 지표 | 정의 | 임계값 |
|------|------|--------|
| 방향 적중률 (Hit Rate) | 예측 방향 == 실제 방향 비율 | [TBD - Phase 2 초기 백테스트 후 확정] |
| IC / Rank IC | score와 실현 수익률의 (순위)상관 — 회귀 신호의 서열력. 절대 예측력(R²)이 아니라 서열력이 실질 가치라는 회귀 신호 평가의 표준 (2026-07-05 추가, [ADR-033]) | [TBD] |
| Precision | TP / (TP + FP) — 파생 등급 기준, 매수/매도 방향별 | [TBD] |
| confidence 캘리브레이션 | 예측 confidence 구간별 실측 방향 적중률 대조 (신뢰도 곡선) — 8.5절 산출식의 사후 검증 (2026-07-05 추가) | [TBD] |
| 샤프 비율 | 단순 매수보유 대비 향상 | [TBD] |
| 최대 낙폭 (MDD) | 모델 기반 전략의 최대 손실 | [TBD] |

> 목표 방향(단순 매수보유 대비 향상)은 [PRD 3절](PRD.md#3-성공-지표-success-metrics) 참조.

**체제 감지 (Regime Detection)** (analyzer 설계 [D-15], 2026-07-04 확정 — 구조 확정, 수치는 SPEC에서 발동 빈도 실측 후 확정):
- **발동**: 지표 3종 **OR** 조건 — VIX 종가 > 30 **또는** VIX 5거래일 변화 > +50% **또는** DGS10(미 10년물 금리) 5거래일 변화 > ±50bp (원천 데이터는 `market_indicators`/`macro_indicators`, collector 기수집). 초안 수치는 SPEC(ANALYZER-REGIME-OBSV-001)에서 백테스트 기간 발동 빈도(연 몇 회·총 며칠) 실측으로 확정한다 — 과다 발동은 신호를 무의미화하고, 과소 발동은 장치를 무의미화하므로 양쪽을 검증한다
- **해제**: 발동 조건 전부 미충족 상태가 5거래일 연속(히스테리시스 — 경계 근처에서 발동/해제가 매일 튀는 것 방지)
- **억제 시 동작**: 신호는 계산하되 파생 등급(`signal`)을 HOLD로 강제하고 `trading_signals.regime_suppressed=true` 저장(모델 자체 판단 HOLD와 체제 억제 HOLD를 구분 — 원 `score`·`lgbm_score`/`xgb_score`는 그대로 보존되어 사후 성능 분석 가능). 가격 밴드도 전 구간 HOLD로 강제 저장(6.6절)
- 체제 감지 발동/해제 시 텔레그램 알림

**성능 저하 알림 조건**: [TBD]

### 6.5 종목 등급 분류 로직

PRD 6.2절에 정의된 A/B/C/F 등급을 자동 분류하는 기준.

**A/B/C 자동 분류 정량 기준**

등급은 **거래 가능성(ADTV 절대 임계값)** 과 **학습 가능성(실보유 일봉 데이터 게이트)** 두 축의 AND 조건으로 분류한다. 두 축 모두 `daily_ohlcv` 테이블에서 계산하며, 외부 순위 API에 의존하지 않는다.

| 등급 | 데이터 게이트 (실보유 일봉) | 일평균 거래대금 (ADTV) |
|------|-----------------------------|------------------------|
| A | 750거래일(약 3년) 이상 | HIGH 임계값 이상 |
| B | 250거래일(약 1년) 이상 | LOW 임계값 이상 (HIGH 미만) |
| C | 위 조건 미충족 (또는 비대표 ETF) | 나머지 |

**ADTV 절대 임계값** (시장별 네이티브 통화, 시장별 독립 판정):

| 시장 | HIGH (A) | LOW (B) |
|------|----------|---------|
| KRX (KOSPI/KOSDAQ) | 500억 원 | 100억 원 |
| US (NYSE/NASDAQ/AMEX) | 20억 달러 ($2B) | 5억 달러 ($500M) |

- 데이터 게이트와 ADTV는 AND 조건. 양쪽 모두 충족해야 해당 등급 부여
- ADTV = 최근 20거래일 `daily_ohlcv.trading_value` 평균. KRX는 KRW, US는 USD 네이티브 단위(원화 미환산)로 시장별 독립 산정
- 데이터 게이트는 `listed_date`가 아닌 **실보유 일봉 수**(`COUNT(daily_ohlcv)`)로 측정 — KIS가 미국 상장일을 제공하지 않아(상장일 NULL 다수) 실보유 일봉이 유일하게 시장 무관 적용 가능하며, ML이 실제 학습하는 데이터량과도 일치. 종목별 가용 이력은 daily_ohlcv 과거 백필([BACKFILL-001/002](#))이 채운다
- 비대표 ETF는 C 유지(아래 중복 ETF 대표 선정 참조). F는 구조적 부적합(아래 F등급 판별 참조)

> **설계 이력 (2026-06-24 재설계)**: 이전 기준("상장 7년/3년 + 시장 전체 거래대금 상위 20%/60% percentile")은 KIS 국내 거래량순위 API(FHPST01710000)가 응답 헤더 `tr_cont` 연속조회를 지원하지 않고 단일 페이지 상위 ~30종목만 반환(2026-06-24 실측)하여 "시장 전체 종목 대상" 백분위 계산이 구조적으로 불가능했다. 그 결과 관심종목 대부분이 percentile 100.0 fallback으로 강등되어 A등급이 2종목만 생성되는 장애가 발생했다. 순위 API 의존을 폐기하고, 이미 매일 수집 중인 `daily_ohlcv` 기반 절대 기준으로 전환했다(절대 유동성이 ML 거래 적합성 판정에 시장 상대 순위보다 더 부합). 상세는 SPEC-COLLECTOR-GRADE-004 참조.

**중복 ETF 대표 선정 알고리즘**:
1. 같은 거래소 + 같은 기초지수 추종 ETF 그룹화
   - 그룹화 키: `(거래소, 기초지수 코드, 배수, 방향, 환헤지 여부)` 5튜플
   - 배수/방향/환헤지가 다르면 별개 상품이므로 같은 그룹으로 묶지 않음 (예: KODEX 200 ≠ KODEX 200 레버리지 ≠ KODEX 200선물인버스2X; KODEX 미국S&P500 ≠ KODEX 미국S&P500(H))
2. **최근 20거래일 일평균 거래대금(ADTV) 내림차순**으로 정렬
3. (이론적 방어 장치) ADTV 동률 시 **상장일 빠른 순** — 실무상 동률은 거의 발생하지 않지만, 발생 시 track record가 긴 ETF가 LP 공급·price discovery 면에서 유리
4. (이론적 방어 장치) 상장일까지 동률 시 **종목코드 ASCII 오름차순** — 최종 결정적 tie-breaker, 재계산 시 동일 결과 보장용
5. 1위만 A/B 등급 부여, 나머지는 C 등급 (데이터 수집만)

**선정 기준 근거**:
- **유동성/슬리피지**: ADTV는 호가 스프레드·체결 슬리피지와 가장 강한 역상관을 가지는 단일 지표. AUM이 크더라도 거래가 거의 없는 ETF는 개인 매매자 입장에서 유동성 트랩이므로 AUM을 1순위로 쓰지 않음
- **Price Discovery**: 거래대금 1위 ETF는 가격 발견이 먼저 일어나는 종목이며, 나머지 ETF들은 LP의 NAV 연동 차익거래로 뒤따라가는 구조. ML 학습 데이터 노이즈가 가장 적고 정보량이 많음
- **수집 가능성**: 거래대금은 일봉 시세 API(`daily_ohlcv.trading_value`)로 매일 확실히 수집 가능. 반면 AUM은 KIS API에서 T+1 지연이 있고, TER은 KIS API 전체에서 제공되지 않음
- **단기 스파이크 방지**: 20거래일 롤링 평균으로 테마 이슈 등 단기 거래대금 스파이크를 흡수하여 대표 교체 빈도를 안정화

**재계산 주기 및 안정성**:
- 주 1회 배치 재계산 (매주 월요일 장 시작 전 KST)
- 신규 상장 유예: 거래이력이 20거래일 미만인 ETF는 대표 후보에서 제외
- 거래정지/관리종목: 재계산 시점 거래정지 상태인 ETF는 자동 제외, 해제 시 다음 사이클에 복귀
- 대표 교체 이력은 별도 테이블(`etf_representative_history`)에 기록하여 analyzer의 모델 재학습 트리거로 활용

**F등급 판별**:
- TDF 계열: 펀드명 또는 상품분류 코드로 감지
- 액티브 ETF: KRX 상품분류 코드 `액티브`로 감지
- F등급도 사용자가 텔레그램으로 수동 변경 가능 (Phase 4에서 구현, Phase 4 이전에는 DB 직접 수정)

### 6.6 가격 밴드 스윕 (Price Sweep → signal_price_bands)

(2026-07-05 신설, [ADR-033](ADR/ADR-033-analyzer-continuous-score-price-bands.md))

**목적**: 장중 등급 판정을 위해 "내일 가격이 p가 되면 등급이 무엇인가"를 마감 후 배치에서 전 가격 구간에 대해 사전 계산한다. 근거 — 장중에 변하는 모델 입력은 가격뿐이다(수급·재무·거시 피처는 전일 마감 값으로 동결). 즉 장중의 모델은 사실상 가격의 1변수 함수이므로, notifier가 장중에 모델을 호출하는 대신 그 함수를 통째로 표(밴드)로 저장해 두고 O(1) 범위 비교로 소비한다. "장중 실시간 추론 없음"(6.2절) 원칙과 정합하며, 실시간 경로(notifier)가 ML 런타임을 전혀 알 필요가 없어 MSA 경계도 유지된다.

**산출 절차** (추론 배치의 마지막 단계 — 신호 생성 직후, 동일 자식 프로세스 내):

1. **그리드 생성**: 종목별 가상 가격 p의 목록.
   - 국내 = 전일 종가 ±30% — **가격제한폭**(상한가/하한가 제도)이 내일 도달 가능한 전 가격을 보장하는 정의역. 학습 결과나 서킷브레이커 수치가 아님
   - 해외 = 가격제한폭이 없으므로 통계적 범위 **±21.5%**(ANALYZER-INFER-001 M7, 2026-09-12 확정 — NAS 프로덕션 DB 해외 유니버스 76종목·278,064행(2007-08-20~2026-09-10)의 일간 등락률 분포에서 SPLIT 아티팩트(확정 이벤트 18건 ±3일) 제외 p99.9=21.25%를 0.5% 그리드 단위로 올림. 초안 ±15%에서 교체)
   - 간격 0.5% (프로퍼티 외부화)
2. **피처 재계산**: 실제 일봉 시계열 마지막에 "종가 = p"인 가상 일봉을 붙여 **가격 파생 피처만** 재계산한다(동결 피처는 마감 값 그대로). 학습과 점 신호 추론은 기술적 피처를 `compute_technical_features()`로 전체 이력에 대해 계산하고, 스윕은 같은 25개 피처를 `compute_price_dependent_features()`로 마지막 창만 써서 모든 가격에 대해 한 번에 계산한다(둘 다 `features/technical.py`의 순수 함수). 동결하는 수급 피처는 세 경로 모두 `compute_supply_demand_features()`를 쓴다. 기술적 피처의 정의가 둘이므로 스큐를 구조적으로 막지는 못하며, 두 함수의 열 집합과 값을 비교하는 자동 테스트, 배포 전 운영 데이터 대조(2026-12-28, 국내 120·해외 112개 (종목, horizon) 조합에서 격자 등급·밴드 불일치 0건), 실행 중 등급 비교로 확인한다. 실행 중 비교는 병합 전 격자 중앙의 등급을 BASE·PROMOTE·DEMOTE 경계마다 점 신호와 대조하고, 다르면 WARN을 남기되 저장은 막지 않는다(SPEC-ANALYZER-INFER-003, 2026-12-29 배포 — 종전 "3자 간 피처 스큐를 구조적으로 방지" 서술 정정). 가상 일봉의 당일 미확정 값(거래량·고가·저가)은 전일 실제값으로 동결한다(ANALYZER-INFER-001 M7 확정, 2026-09-12 — 초안대로 채택). 대안(가상 종가에 비례해 고가·저가·시가를 함께 스케일링)을 실측 비교한 결과, 비례 스케일링은 KBAR 계열 5개 피처(KMID/KLEN/KUP/KLOW/KSFT — 전부 시가 정규화 비율)를 그리드 전 구간에서 수학적으로 상수화시켜(비례 스케일 하에서 분자·분모가 동일 비율로 스케일되어 항등 — 실측: 6개 표본 종목 전부 KUP/KLOW 표준편차 정확히 0.000000) 그리드 위치를 구분하는 정보를 완전히 잃는다. 현재(동결) 규칙은 그리드의 90~97%가 당일 실제 [저가,고가] 범위를 벗어나(실측: domestic 3종목 93~97%, overseas 3종목 90~95%) 그 구간에서 KUP/KLOW가 음수(실제 캔들에서는 결코 나타나지 않는 값, 그리드 포인트의 절반가량에서 발생)가 되는 근사를 감수하지만, 이는 위 "한계" 절이 이미 명시한 "가격만 변하고 나머지는 전일과 동일"이라는 근사의 필연적 귀결이며 트리 모델은 학습 분포 밖 값에 대해서도 리프 외삽으로 안정적으로 처리한다 — 정보를 보존하는 현재 규칙이 더 낫다.
3. **score 곡선**: 종목×그리드 전 행을 행렬로 묶어 포인트 모델에 일괄 predict → 앙상블 규칙(6.1절 — **신호와 동일 규칙**) → 종목·horizon별 score(p) 곡선. 분위수 보조 모델은 스윕에 사용하지 않는다(아래 "한계" 참조)
4. **이원 경계 산출(히스테리시스 내장, 연속 파티션)**: score 축에서 등급 경계에 마진 δ(프로퍼티, 초기값은 NOTIFIER-FILTER-001과 합동 확정 — 착수 시점 잠정값은 6.1절 실측 경계표와 함께 산출·저장, INFER-001 M4)를 적용해 **승급(PROMOTE) 경계 = 경계 + δ·방향**, **강등(DEMOTE) 경계 = 경계 − δ·방향** 두 세트의 등급 함수를 만들고, 그리드 포인트마다 등급을 매겨 run-length로 분할한다. 트리 모델 score는 가격에 대해 구간 상수(계단형)라 불연속이므로 경계를 격자점 사이 직선으로 추정할 수 없다 — 그래서 조각 병합(5단계) 뒤 살아남은 내부 경계만, 그 경계가 놓인 격자 칸 안에서 이분 탐색으로 정밀화한다(REQ-AIR-011). 경계당 최대 8회 반복, 가격은 소수점 넷째 자리(`DECIMAL(18,4)`)로 양자화하며, 앞 밴드 등급이 유지되면 하한을 중간값으로, 아니면 상한을 중간값으로 좁혀 **최종 상한(위 끝)을 저장 경계로 채택**한다(SPEC-ANALYZER-INFER-002 PD-2, 2026-10). 정련은 2단계의 피처 계산 경로를 그대로 재사용해 학습·추론·스윕 3자 간 피처 스큐 방지 원칙을 정련 단계에도 유지한다. 이 정밀화로 경계의 실제 정밀도가 격자 간격(0.5%)에서 전일 종가의 0.00195%(0.5%/2⁸) 폭까지 좁혀진다(전일 종가가 약 5.12 이상일 때 — 그 아래에서는 넷째 자리 양자화 단위 0.0001이 최종 구간 폭의 하한이다). 아래 컬럼 윤곽의 반개구간 연속 파티션 계약이 성립하는 근거는 이 정밀도가 아니라 인접 두 밴드가 같은 경계 가격을 공유해 저장한다는 점이다
5. **조각 병합 후처리(비단조 대응)**: 트리 모델의 비단조성(모멘텀 피처는 가격↑→score↑, 과열 피처는 반대 + 계단형 출력)으로 폭이 좁은 등급 조각이 생길 수 있다 — 폭 < 임계(프로퍼티, **1% 확정 — ANALYZER-INFER-001 M7 실측, 2026-09-12**)인 조각은 인접 밴드에 병합한다(측정 근거: domestic D60 실제 챔피언 모델 표본 12종목 — 원시 밴드(병합 전 run-length) 중 그리드 1칸 폭 "슬리버"는 임계 1%에서 100%(41/41) 병합되고 2칸 이상 폭의 정상 전환 밴드는 0%(0/80) 병합됨 — 슬리버를 전량 흡수하는 최소 임계값이자 정상 전환 정보를 보존하는 경계. 1.5%부터 정상 밴드 병합 시작(16%). 착수 시점 초안값과 동일하게 확정됨 — 측정이 초안을 검증한 사례. overseas D60은 aaa-infra#163 결함으로 실측 불가). 대안인 monotone constraints(가격 파생 피처 단조 제약 학습)는 ANALYZER-TRAIN-001에서 성능 대조 실험 후 채택 여부 결정 [초기 미적용 — 어느 피처에 어느 방향 제약이 옳은지 자체가 모델링 결정이며 성능 훼손 위험]
6. **저장**: `signal_price_bands` INSERT

**저장된 스윕 건너뛰기** (SPEC-ANALYZER-INFER-003, 2026-12-29 배포): (종목, 거래일, horizon)의 PROMOTE 밴드, DEMOTE 밴드, 가격 곡선(`signal_price_curves`)이 모두 저장되어 있으면 위 절차를 수행하지 않는다. 하나라도 없으면 전체 스윕을 수행해 빠진 결과만 저장하고 기존 행은 바꾸지 않는다. 이 판정은 `model_version`을 보지 않으므로 같은 거래일에 모델이 바뀌어도 다시 계산하지 않는다. 건너뛰어도 점 신호의 저장 시도와 발행은 그대로 수행하며, 종목 스킵이나 부분 실패로 세지 않는다.

**`signal_price_bands` 컬럼 윤곽** (타입 정밀화·인덱스는 ANALYZER-SCHEMA-001): `stock_id`(FK), `trade_date`(기준 일봉 날짜 — 밴드의 적용 대상은 익거래일 장중), `horizon`(D20/D60), `boundary_set`(PROMOTE/DEMOTE), `band_seq`, `price_low`, `price_high`, `signal_class`(5클래스), `regime_suppressed`, `model_version`, `created_at`. 같은 (`stock_id`, `trade_date`, `horizon`, `boundary_set`) 안에서 `band_seq` 오름차순 밴드는 경계 가격을 공유하는 연속 파티션이다 — 인접 밴드는 경계 가격을 공유하고, 내부 밴드는 반개구간 `[price_low, price_high)`(공유 경계 가격은 `price_low`로 갖는 쪽, 즉 상위/뒤 밴드에 속함)이며, **마지막 밴드만 상한을 포함**해 클램프 판정 없이 그 가격을 조회한다 — notifier `BandPartition.lookup`의 조회 규칙과 일치한다(SPEC-ANALYZER-INFER-002 REQ-AIR-002)

**`signal_price_curves`** (신설, [SPEC-SIGNAL-PRICECURVE-001](../../.moai/specs/SPEC-SIGNAL-PRICECURVE-001/spec.md), Flyway `V50__analyzer_create_signal_price_curves.sql`): 밴드 스윕이 산출하는 그리드별 score(`grid_scores`)를 폐기하지 않고 (`stock_id`, `trade_date`, `horizon`)당 1행의 JSON 커브로 전량 저장한다. 컬럼: `stock_id`(FK), `trade_date`, `horizon`(D20/D60), `prev_close`(그리드 중심, 디버그/감사용), `grid_step_pct`(이 행의 그리드 해상도), `curve`(JSON, `[{"price":..,"score":..}, ...]` 그리드 오름차순 배열), `model_version`, `created_at`. `signal_price_bands`와 달리 `boundary_set`·`regime_suppressed` 컬럼을 두지 않는다 — `grid_scores`는 `evaluate(grid)` 1회 평가로 PROMOTE/DEMOTE 양쪽에 공유되고, 커브는 항상 억제 전 원값이라 "억제된 버전"이 애초에 존재하지 않기 때문이다(UNIQUE 키는 (`stock_id`, `trade_date`, `horizon`) 하나뿐). notifier는 이 커브를 장전 참조 데이터에 적재해 발동 체결가에서 선형 보간(최근접 두 그리드 포인트, 범위 밖은 클램프)한 표시 score를 산출하며, 커브가 없을 때만 전일 종가 기준 신호 score로 폴백한다(8.1절 1단계와 연동).

**소비 규칙 (notifier — 8.1절 1단계와 연동)**:
- 장 시작 전 cron에서 당일 밴드를 프로세스 메모리에 적재(notifier 참조 데이터 장전 스냅샷에 통합). 틱 경로 DB 동기 조회 금지 원칙 유지
- 유효 등급 초기값 = 전일 종가가 속한 DEMOTE 파티션의 등급
- **전환 판정 규칙**: 틱 가격에 대해 PROMOTE·DEMOTE 두 파티션의 등급이 **일치**할 때만 그 등급으로 전환한다. 두 파티션이 불일치하는 구간(= 이원 경계 사이 데드존)에서는 현재 유효 등급을 유지한다. **이 규칙이 히스테리시스의 구현 전부다** — 별도 히스테리시스 필터 로직 불요(8.2절). 한계: score 축 마진 δ가 가격 그리드로 투영되며 데드존 폭이 0이 되는 종목이 실측됐다(2026-09-30). 이 경우의 플래핑은 8.1절 3단계 확증(전환 유형별 유지 시간)이 알림 단에서 흡수하며, 원인 수정은 analyzer 후속 SPEC 소관
- 그리드 밖 가격(해외 급변동일 때만 가능): 최외곽 밴드로 클램프 + 관측 메트릭 기록

**한계 — 명시적으로 수용하는 근사** ([ADR-033]에 기각 대안과 함께 기록):
- 밴드는 "장중 가격 p를 가상 종가로 간주하고 나머지 조건은 전일과 동일"이라는 근사다. 장중 악재·수급 급변으로 인한 하락과 노이즈 조정을 구분하지 못한다. 그 방어는 notifier에 그대로 유지되는 거래량·ATR·시간대 필터와 확증(전환 유형별 유지 시간)이 담당한다 — **밴드 = 모델 의견, 나머지 필터 = 그 의견을 지금 믿어도 되는가**의 역할 분담
- confidence는 실제 종가 기준으로 신호당 1회만 산출하며 가격별로 재계산하지 않는다(예측구간의 가격 민감도는 2차 효과로 판단 — 필요성이 운영 데이터로 입증되면 후속 개선 후보)
- 밴드 유효기간은 익거래일 하루다 — 동결 피처가 매 마감 갱신되므로 같은 모델이라도 밴드는 매일 달라지며, 스윕은 매 영업일 재수행한다

**체제 억제 연동**: 체제 감지(6.4절) 발동 시 밴드의 `signal_class`를 전 구간 HOLD로 강제하고 `regime_suppressed=true`로 저장한다 — notifier가 체제 상태를 별도로 알 필요 없이 밴드만으로 일관 동작. 원 score 기준 밴드는 저장하지 않는다(원 score는 `trading_signals`에 보존되므로 사후 재현 가능).

**비용**: 시장당 A·B등급 ~60종목 × 그리드 ~120 × horizon 2 ≈ 1.4만 행 predict — 트리 부스팅 배치 추론으로 N100에서 초 단위 예상. 메모리 영향은 **400MB 컨테이너 limit 내 실측 확정**(ANALYZER-INFER-001 M8, 2026-09-13 — NAS 프로덕션 `aaa-analyzer` 컨테이너에서 실제 활성 챔피언 모델로 `ru_maxrss` 측정, 아래 표 참조).

정련(4단계)이 추가한 평가 비용은 종목-일 단위로 실측됐다(SPEC-ANALYZER-INFER-002 T4, 2026-10-08 — 국내 D60(xgboost) 16종목 × 5거래일 = 80 종목-일, 로컬 Apple Silicon 기준, NAS(N100) 절대 시간은 미측정): 종목-일당 내부 경계 평균 11.26개(설계 추정 6.6개의 약 1.7배), (종목, horizon)당 예측 호출(booster 로드)이 1회 → 9회(격자 1 + 정련 최대 8, 80/80 전부 상한 도달)로 늘어나고, 평가 행 증가율은 평균 +55.5%(최대 +117.4%), 스윕 소요 시간 증가율은 합계 +64.8%(종목-일 중앙값 +64.8%, p90 +98.9%, 최대 +125.7%)다. 설계 단계 추정(PD-2, 평가 행 기준 최대 약 +44%)을 초과한 원인은 경계 수이며(경계당 평가 수 자체는 추정 상한 8회 이하로 실측됨), 사용자는 이 비용 초과를 수용하고 현 설계(PD-2의 상한 8회 변경 없음)로 진행을 승인했다(2026-10-08, SPEC-ANALYZER-INFER-002 progress.md §E.4 S6).

---

## 7. 피처 엔지니어링

### 7.1 피처 카테고리 개요

| 카테고리 | 공급원 | 적용 대상 |
|----------|--------|-----------|
| 기술적 지표 | OHLCV (일봉) | 전 종목 |
| 수급 | KIS 수급 API, 공매도 API | 전 종목 |
| 거시경제 | ECOS, FRED, KIS 금리 | 전 종목 공통 피처 |
| 시장 지수 | KOSPI/KOSDAQ/S&P500/NASDAQ | 전 종목 공통 피처 |
| 환율/VIX | 한국수출입은행/CBOE/FRED | 전 종목 공통 피처 |
| 뉴스 (Phase 1) | KIS `news_title` | 개별 종목 |
| 뉴스 감성 (Phase 2 이후) | 네이버 뉴스 API, GDELT | 개별 종목 |
| 시간외 갭 | yahoo Pre/After-Hours 가격 | 미국 종목 (거래량 이상치는 보류, [ADR-030](ADR/ADR-030-extended-hours-gap-only-volume-deferred.md)) |
| 종목 속성 | MySQL 종목 마스터 | 전 종목 (풀링 모델 구분용) |

### 7.2 기술적 지표 피처

[TBD - Phase 2 모델 설계 시 확정. 이동평균, RSI, MACD, 볼린저밴드, ATR 등 표준 지표 포함 예정]

### 7.3 수급 피처

**투자자별 매매동향**
- 기관/외국인/개인 순매수 금액 및 비율
- N일 누적 순매수 (이동 합계)

**공매도 피처**

| 피처 | 출처 | 계산 방법 |
|------|------|-----------|
| `SVR` | FINRA Daily Short Volume | `ShortVolume / TotalVolume` |
| `SVR_ma5` | - | SVR 5일 이동평균 |
| `SVR_ma20` | - | SVR 20일 이동평균 |
| `SVR_zscore` | - | SVR Z-score |
| `SVR_spike` | - | SVR Z-score 임계값 초과 여부 |
| `SI_pct_float` | FINRA Short Interest (반월) | 유동주식 대비 공매도 잔고 비율 |
| `SI_ratio` | - | Days to Cover (공매도잔고 / 일평균거래량) |
| `SI_change_pct` | - | 전 반월 대비 변화율 |
| `SI_zscore_6m` | - | 6개월 Z-score |
| `SI_SVR_divergence` | 복합 | SI 하락 + SVR 상승 → 신규 공매도 진입 시그널 |

- FINRA Short Interest는 월 2회 갱신 → LOCF(Last Observation Carried Forward)로 일별 확장

### 7.4 거시경제 피처

| 피처 | 출처 | 주기 |
|------|------|------|
| 기준금리 (한국) | 한국은행 ECOS | 변경 시 |
| CPI (한국) | 한국은행 ECOS | 월 |
| GDP 성장률 (한국) | 한국은행 ECOS | 분기 |
| 경상수지 (한국) | 한국은행 ECOS | 월 |
| 단기 시장금리 (CD·콜 등) | KIS `comp_interest` | 일 |
| 국고채(3/5/10년)·회사채 금리 | 한국은행 ECOS | 일 |
| 기준금리 (미국, DFF) | FRED | 일 |
| 국채 10년물 (미국, DGS10) | FRED | 일 |
| CPI (미국, CPIAUCSL) | FRED | 월 |
| GDP 성장률 (미국) | FRED `A191RL1Q225SBEA` | 분기 |
| 실업률 (미국, UNRATE) | FRED | 월 |
| VIX 지수 | CBOE → FRED → yfinance | 일 |
| USDKRW 환율 | 한국수출입은행 → ECOS → yfinance | 일 |

### 7.5 뉴스 피처

**Phase 1 (NLP 없이)**

| 피처 | 계산 방법 |
|------|-----------|
| `news_count_daily` | 당일 뉴스 제목 수 |
| `news_volume_zscore` | 뉴스 수 Z-score (20일 기준) |
| `news_spike_flag` | Z-score 임계값 초과 여부 |
| 키워드 이벤트 플래그 | 실적/인수합병/소송/배당 등 문자열 매칭 → 이진 플래그 |

**Phase 2 이후 (감성 분석)**

| 대상 | 모델 | 본문 소스 |
|------|------|-----------|
| 한국 종목 | KB-BERT / KB-ALBERT | 네이버 뉴스 검색 API (25,000건/일) |
| 미국 종목 | FinBERT (F1 90.8%) | GDELT (무료) |

- GDELT 도입 시점은 [PRD 7.4절](PRD.md#74-기타-외부-api)에 정의된 조건에 따른다. 도입 이전에는 이 피처 경로를 비활성화한다

### 7.6 틱 데이터 활용 (타이밍 평가 전용)

WebSocket 실시간 체결/호가 데이터는 ML 학습 피처로 사용하지 않는다. notifier의 규칙 기반 타이밍 평가에서만 소비한다.

| 데이터 | 출처 | 용도 |
|--------|------|------|
| 실시간 체결가/체결량 | WebSocket (`H0STCNT0`) | 가격 밴드 판정(6.6절 — 유효 등급 산출·전환 감지), 거래량 조건 평가 |
| 실시간 호가 (매수/매도 잔량) | WebSocket (`H0STASP0`) | 호가 스프레드, 수급 강도 참고 |

- 타이밍 평가 규칙 상세는 [8절](#8-알림-필터-파이프라인)에서 정의

---

## 8. 알림 필터 파이프라인

### 8.1 파이프라인 6단계

신호가 알림으로 발송되기까지 순서대로 적용.

```
[실시간 틱 입력 — stream:tick:domestic / stream:tick:overseas]
    │
    ▼
1. 타이밍 평가 (장중 실시간 — 2026-07-05 개정, [ADR-033])
    │  symbol 필드로 종목 식별
    │  가격 밴드 판정 (6.6절 — 틱 가격 → horizon별 유효 등급 산출)
    │  등급 전환 감지 (유효 등급이 변한 틱만 하류 진행)
    │  거래량 확인 (거래량 임계값)
    │  시간대 필터 (장 초반/마감 전 제외 등)
    │  변동성 필터 (ATR 기준 과열 구간 제외)
    ▼
2. 히스테리시스 (밴드 이원 경계에 내장 — 6.6절 데드존 규칙)
    │  경계 진동은 1단계 밴드 판정에서 이미 제거됨 (별도 로직 없음, 8.2절)
    ▼
3. 확증
    │  새 유효 등급이 전환 유형별 유지 시간 동안 끊김 없이 유지됐는지 확인 (체결 건수는 쓰지 않는다)
    │  전환 전 등급은 기준 등급 (열린 후보가 없을 때의 유효 등급)
    ▼
4. 쿨다운
    │  억제 시간 경과 확인 (장 시작 시 리셋)
    ▼
5. Confidence 방향성 검사
    │  confidence 추세 (강화 / 약화) 반영
    ▼
6. Tier 분류 및 라우팅
    │
    ├── Tier 1 → 개별 즉시 발송 (3단계 확증 통과 후)
    ├── Tier 2 → 개별 즉시 발송 (필터 통과 시)
    └── Tier 3 → 집계 알림 또는 일일 리포트
```

**필터 상태 저장소**

모든 필터 상태는 notifier가 Redis에 저장·관리한다. analyzer는 순수 신호(등급 + confidence)만 발행한다.

| 상태 | Redis Key 패턴 | TTL |
|------|---------------|-----|
| 타이밍 평가 상태 | `filter:timing:{종목코드}:{horizon}` | `EXPIREAT` 장 종료 시각 |
| 현재 유효 등급 (밴드 판정 결과) | `filter:grade:{종목코드}:{horizon}` | `EXPIREAT` 장 종료 시각 (2026-07-05 신설, [ADR-033]) |
| 확증 대기 후보 (기준 등급·후보 등급·전환 체결 시각(유지 측정 시작점)) | `filter:confirm:{종목코드}:{horizon}` | `EXPIREAT` 장 종료 시각 |
| 억제 방출 이력 (대기 억제를 (전환 쌍, 사유)당 한 번만 기록) | `filter:recorded:{종목코드}:{horizon}` | `EXPIREAT` 장 종료 시각 (SPEC-NOTIFIER-FILTER-002 신설) |
| 쿨다운 만료 시각 | `filter:cooldown:{종목코드}:{horizon}:{tier}` | 쿨다운 시간 TTL 자동 만료 |
| Confidence 추이 버퍼 | `filter:confidence:{종목코드}:{horizon}` | `EXPIREAT` 장 종료 시각 |
| 신호 상태 (당일 신호의 등급·score·confidence — 게이트/전환 유형 판정용) | `filter:signal:{종목코드}:{horizon}` | 다음 신호 도착까지 (다일 수명 — `EXPIREAT` 장 종료 정책의 명시적 예외, notifier 설계 [D-6] 2026-07-05) |

- 장 종료 시 초기화: 필터 키에 `EXPIREAT`로 해당 시장 장 종료 시각을 설정하여 TTL 자연 만료로 처리. 별도 삭제 cron 불필요 (`KEYS` 비활성화 정책과 충돌 없음). 예외는 `filter:signal:*`(다일 수명, 위 표)
- 모든 Key는 `filter:` 네임스페이스로 관리
- **horizon 차원 분리** (notifier 설계 [D-7], 2026-07-05 확정): 단기(D20)/중기(D60)는 독립 신호이므로 게이트·필터 상태·쿨다운·알림을 horizon별로 완전 분리한다. 알림 메시지에 [단기]/[중기] 표기 필수
- ~~`filter:hysteresis:{종목코드}`~~ **폐기 (2026-07-05, [ADR-033])**: 히스테리시스는 밴드 이원 경계로 구현(6.6절·8.2절) — 별도 상태 키 불요

### 8.2 히스테리시스

경계 구간에서 유효 등급이 반복 진동(플래핑)하는 것의 방지.

**✅ 방식 확정 (2026-07-05, [ADR-033])**: 별도 필터가 아니라 **가격 밴드의 이원 경계로 구현**한다 — analyzer가 스윕 시 score 축 마진 δ로 승급(PROMOTE)/강등(DEMOTE) 경계 가격 2세트를 산출하고(6.6절 4단계), notifier는 두 파티션의 등급이 일치할 때만 전환·불일치(데드존)면 유지한다. 유일한 파라미터는 δ(프로퍼티 외부화, 초기값 NOTIFIER-FILTER-001에서 확정).

- 종전 후보 기각 사유: **confidence 밴드 방식** — confidence는 방향 확신 축의 값이라 크기(등급 경계) 진동을 막지 못함(축이 다름). **연속 유지 횟수 방식** — 3단계 확증 카운터와 기능 중복(notifier 설계 [D-9] 지적)(확증은 이후 체결 건수가 아닌 전환 유형별 유지 시간으로 바뀌었다 — 히스테리시스가 아닌 3단계 확증 조건, SPEC-NOTIFIER-FILTER-002)

### 8.3 방향 전환 유형별 확증/쿨다운

전환 유형은 **장중 유효 등급 전환(밴드 판정, `filter:grade` 변화)** 에 적용된다 (2026-07-05, [ADR-033] — 종전에는 일 단위 신호 전환만 존재했으나, 밴드 도입으로 등급 전환이 장중에 발생한다). "직전 등급"의 기준은 기준 등급(열린 후보가 없을 때의 유효 등급)이다 — 확증 대기 중 되돌아온 등급은 전환으로 보지 않는다. 당일 신호 대비 전환 유형 판정에는 `filter:signal:*`의 신호 등급을 참조한다.

| 전환 유형 | 예시 | 유지 시간 | 쿨다운 | 긴급도 |
|-----------|------|-----------|--------|--------|
| 직접 전환 | BUY → SELL, SELL → BUY (STRONG 도착 포함, 예: BUY → STRONG_SELL) | 5분 | 없음 | 높음 |
| HOLD 이탈 (방향 → HOLD) | BUY → HOLD, SELL → HOLD (STRONG 출발 포함) | 7분 | [TBD] (짧음) | 중간 |
| HOLD 진입 (HOLD → 방향, STRONG 아님) | HOLD → BUY, HOLD → SELL | 10분 | [TBD] (김) | 낮음 |
| HOLD 진입·STRONG 도착 | HOLD → STRONG_BUY, HOLD → STRONG_SELL | 15분 | 기존 규칙(FILTER-001) — 이 개정 범위 밖 | — |
| 순수 강도 강화 | BUY → STRONG_BUY, SELL → STRONG_SELL | 10분 | 기존 규칙(FILTER-001) — 이 개정 범위 밖 | — |
| 강도 완화 | STRONG_BUY → BUY, STRONG_SELL → SELL | 7분 | 기존 규칙(FILTER-001) — 이 개정 범위 밖 | — |

- 유지 시간은 운영 튜닝 대상이며 `notifier.filter.dwell.*`로 외부화된다
- 직접 전환 ≤ HOLD 이탈, 강도 완화 ≤ HOLD 진입, 순수 강도 강화 ≤ HOLD 진입·STRONG 도착 순서는 기동 시 강제된다(SPEC-NOTIFIER-FILTER-002)

**Tier별 쿨다운**

| Tier | 조건 | 쿨다운 |
|------|------|--------|
| Tier 1 (STRONG) | 같은 방향 반복 알림만 | [TBD] |
| Tier 2 (방향 전환) | 전환 유형별 비대칭 | 위 표 참조 |
| Tier 3 | 집계 라우팅 | 해당 없음 |

**쿨다운 리셋 조건**: 장 시작 시 모든 쿨다운 초기화

### 8.4 Confidence 방향성 검사

- confidence 값이 연속으로 강화(상승) 중이면 필터 완화
- confidence 값이 약화(하락) 중이면 필터 강화 또는 HOLD 강등
- 구체 임계값: [TBD]

### 8.5 Tier 분류 기준

**confidence 산출식 (2026-07-05 개정, [ADR-033])**: **분위수 회귀 예측구간 기반 방향 적중 확률 근사.** 종전 "방향별 확률 합"(analyzer 설계 [D-12], 2026-07-04)은 회귀 전환으로 클래스 확률이 소멸하여 대체한다.

```
σ = (p90 − p10) / 2.563            # 정규 근사: 80% 예측구간 폭 → 표준편차
confidence = Φ(|score_ens| / σ)    # P(실현 수익률의 부호 == score의 부호)의 근사, Φ = 표준정규 CDF
```

- `p10`/`p90`은 LightGBM 분위수 보조 모델(6.1절) 출력. 분위수 교차(p10 > p90) 발생 시 정렬 후처리
- `score_ens` = 0(앙상블 부호 불일치)이면 confidence = 0.5 (방향 무정보). 값 범위: 0.5(무정보) ~ 1.0(확실)
- **역할 분리는 종전과 동일하게 계승**(ADR-031 → ADR-033): 등급·`score`가 **크기**(얼마나 움직일까)를, confidence가 **방향 확신**(그 방향 판단이 맞을 확률)을 각각 전달한다. 예: 과거 유사 패턴이 일관되게 +8% 부근이면 [p10,p90]이 좁아 confidence 높음, +20%/−4%로 들쭉날쭉한 도박성 패턴이면 구간이 넓어 confidence 낮음 — score만으로는 이 둘을 구분할 수 없다
- 캘리브레이션 검증(예측 confidence vs 실측 적중률, 6.4절 지표)은 백테스트에서 수행. Isotonic 등 보정은 개선 후보
- 산출식은 모델 메타(`trading_signals.model_version` 귀속)에 기록한다.

**알림 메시지 표기 (2026-07-05 확정)**: Tier 1/2 알림 본문에는 등급 + **score(예상 수익률 y%, 예: "+4.3% 예상")** + confidence + [단기]/[중기](horizon)를 함께 표기한다. score 표기는 경계를 간신히 넘은 신호와 확실히 넘은 신호를 수신자가 구분할 수 있게 한다.

| Tier | 조건 | 라우팅 |
|------|------|--------|
| Tier 1 | STRONG_BUY 또는 STRONG_SELL + confidence ≥ [TBD] | 즉시 텔레그램 발송(집계·리포트로 미루지 않는 개별 발송 — 3단계 확증(유지 시간) 통과 후) (같은 방향 반복 시 쿨다운 적용, Tier별 쿨다운은 8.3절에서 정의) |
| Tier 2 | 방향 전환 신호 (8.3절 유형) | 즉시 발송 (필터 통과 시) |
| Tier 3 | 나머지 신호 변동 | 집계 알림 또는 일일 리포트 |

---

## 9. 주문 실행 흐름

### 9.1 주문 흐름 7단계

```
1. 트리거
   ├── STRONG 등급 알림의 [매수]/[매도] 인라인 버튼 탭
   └── 텔레그램 명령어 직접 입력 (예: /buy 삼성전자 10)

2. 수량/금액 입력
   └── 사용자가 매번 직접 지정 (시스템 기본값 없음)

3. 주문 확인 메시지 표시 (1차 확인)
   ├── 종목명, 수량, 가격 유형(시장가/지정가), 예상 금액 표시
   └── 인라인 버튼: [확인] / [취소]

4. 사용자 최종 확인 (2차 확인)
   ├── Telegram User ID 화이트리스트 권한 검사
   ├── 주문 요약 재표시 + "최종 실행" 인라인 버튼 (실수 터치 방지)
   └── 확인 대기 만료: 10분 이내 미응답 시 자동 취소
       (만료된 확인 요청의 인라인 버튼은 비활성화)

5. 멱등성 검증
   ├── 콜백 중복 체크 (lock:callback:{callback_query_id}, SET NX)
   ├── 주문 멱등성 키 등록 (idempotency:order:{order_id}, SET NX)
   └── 중복 감지 시: "이미 처리 중" 알림 → 흐름 종료

6. 한도 예약 + KIS API 주문 실행
   ├── Reserve: Lua 스크립트로 주문 금액만큼 일일 한도 원자 예약 → 초과 시 주문 거부 + 알림
   ├── KIS API 주문 실행
   └── Confirm / Cancel: 체결 성공 금액 확정, 미체결 금액 예약 해제

7. 결과 알림
   └── 체결 완료 / 실패 사유 텔레그램 발송
```

### 9.2 주문 안전 한도 (Safety Limits)

| 항목 | 정책 |
|------|------|
| 단일 주문 최대 금액 | [TBD] (환경 변수로 외부화) |
| 일일 총 주문 금액 한도 | [TBD] (환경 변수로 외부화) |

- 일일 주문 한도는 KIS API 제약이 아닌 프로젝트 자체 Safety Limit이며, **Reserve-Confirm-Cancel 패턴**으로 원자 처리:

| 단계 | 시점 | Lua 스크립트 동작 |
|------|------|-------------------|
| Reserve | KIS API 호출 전 | `(confirmed + reserved + 주문금액) ≤ 한도` 검증 → 통과 시 `reserved` 증가 |
| Confirm | KIS API 체결 성공 | `reserved` 감소 + `confirmed` 증가 (체결 금액만큼) |
| Cancel | KIS API 실패 또는 미체결 | `reserved` 감소 (예약 해제) |

- 일일 한도 리셋 시점: 시장 개장 기준 (한국 09:00 KST, 미국 서머타임 기간 22:30 KST·해제 기간 23:30 KST). 자정 리셋 시 한도 2배 우회 가능하므로 개장 기준 적용
- 한도 초과 시: 주문 거부 + 사용자 알림
- 모든 한도는 환경 변수로 관리하며, 기본값을 보수적으로 설정
- Cancel 실패 안전망: Cancel Lua 호출 실패 시 로그 기록 + 시스템 채널 알림. 한도 키 TTL(다음 개장 시각)에 의해 자연 리셋되므로 영구 누수 없음

### 9.3 권한 제어

주문 권한 검사는 **aaa-trader가 단독 수행**한다. aaa-notifier는 화이트리스트 검사를 수행하지 않는다.

**KIS 주문 API 호출 권한 분리**: KIS 주문 API(`POST /uapi/domestic-stock/v1/trading/order-*` 등)는 aaa-trader에서만 호출한다. collector를 포함한 다른 서비스는 주문 관련 API 의존성을 코드에 포함하지 않는다. 앱키는 서비스별 `.env` 파일로 물리 분리되어 있으며(`.env.collector`: 수집 전용, `.env.trader`: 주문 전용), collector 침해 시에도 주문 실행 경로가 차단된다.

| 항목 | 설명 |
|------|------|
| 검사 주체 | aaa-trader |
| 적용 명령 | `/buy`, `/sell` 및 알림 인라인 버튼 탭 이벤트 |
| 화이트리스트 관리 | 환경 변수로 관리 (`.env`), 복수 User ID 지원 |
| 미등록 계정 처리 | 명령 무시 + 시스템 채널 즉시 알림 (User ID 포함) |

- 2차 인증: 도입하지 않음. User ID 화이트리스트 + 봇 토큰 보호(`.env` 권한 600, Git 커밋 방지)로 충분. 토큰 유출 시 즉시 재발급으로 대응
- [TBD - Phase 4 착수 전] 텔레그램 명령 입력값 검증: 종목코드/수량 형식 검사, 음수·비정상 값 거부

---

## 10. 배포 환경

### 10.1 인프라 구성

| 구성 요소 | 장비 | 용도 |
|-----------|------|------|
| 운영 서버 (추론 + 서비스) | UGREEN DXP2800 NAS (Intel N100, 32GB RAM) | 전체 서비스 운영 |
| ML 학습 | MacBook M5 Pro (18코어, 48GB RAM) | 주말 재학습 전용 |
| 모델 공유 스토리지 | NAS NFS/SMB | 학습 결과 → 추론 전달 |

### 10.2 CI/CD 파이프라인

```
main 푸시 (on: push: main)
    │
    ▼
GitHub Actions — CI (빌드 + 테스트)
    │  semantic-release → Git 태그(v1.2.3) 생성
    ▼
태그 푸시 (on: push: tags)
    │
    ▼
GitHub Actions — Docker (GHCR 빌드 + 푸시)
    │
    ▼
GitHub Actions — Deploy (self-hosted runner on NAS)
    │  docker compose up -d --wait --wait-timeout 180 collector
    ▼
Docker Compose (NAS)
    │  healthcheck healthy 확인 후 완료
    ▼
GitHub Actions UI — 성공/실패 즉시 확인
    │
    ├─ 실패 + 마이그레이션 없음 → 이전 digest로 자동 롤백
    │
    └─ 실패 + 마이그레이션 포함 → 자동 롤백 불가
            │
            ▼
        텔레그램 알림 — 수동 롤백 필요
```

**배포 역할 분담 (자동 vs 수동)**:
- GitHub Actions CD는 앱 서비스 이미지 배포만 자동화한다 (위 흐름도 전체가 이 범위)
- aaa-infra 레포의 설정 파일 변경(`docker-compose.yml`, Nginx 설정 등)은 개발자가 `scp`로 NAS에 수동 배포한다
  - `deploy.yml`은 `--project-directory "$AAA_INFRA_DIR"`로 NAS 호스트의 `docker-compose.yml`을 직접 참조하므로, 설정 파일을 NAS에 먼저 배포해야 CD가 올바르게 동작한다

- `docker compose up` 방식의 배포 중 다운타임(컨테이너 재생성 → healthy 확인까지 수십 초~수분)을 허용된 트레이드오프로 수용 ([ADR-020](ADR/ADR-020-zero-downtime-deployment-deferred.md))
- GHCR 인증은 `GITHUB_TOKEN`을 사용. 빌드+푸시 단계(`docker.yml`)는 `permissions: packages: write`, Deploy 단계(self-hosted runner pull)는 `permissions: packages: read`로 각각 선언하여 최소 권한 원칙을 적용 ([ADR-018](ADR/ADR-018-github-actions-cd.md))

**Docker 이미지 태그 전략**:
- 릴리스 시 GHCR에 3가지 태그 동시 push:
  - `:v1.2.3` — 불변 태그, 롤백 및 감사 기준점
  - `:latest` — 앱 서비스 배포 대상 (docker-compose.yml에서 앱 서비스가 사용)
  - `:sha-<commit>` — 트레이서빌리티, 디버깅
- 인프라 이미지(MySQL, Redis)는 고정 버전 태그 사용 → Dependabot PR로 관리

**자동 버저닝 (semantic-release)**:
- 커밋 메시지 기반 SemVer 자동 결정: `feat` → minor, `fix`/`perf` → patch, `!` → major, `revert` → patch (기본 fallback)
- 커스텀 `releaseRules`는 기본 규칙을 대체하지 않고 우선 평가되며, 매칭되지 않으면 기본 규칙이 fallback으로 적용
- Gitmoji + Conventional Commits 하이브리드 형식 지원: `@semantic-release/commit-analyzer`의 커스텀 `headerPattern`으로 `✨ feat(scope): ...` 파싱
- Java 서비스: semantic-release + `gradle-semantic-release-plugin` (`gradle.properties` 버전 자동 업데이트)
- Python 서비스: python-semantic-release + 커스텀 파서 (`pyproject.toml` 버전 자동 업데이트)
- 흐름: main 머지 → semantic-release → Git 태그(v1.2.3) → `on: push: tags` → Docker Buildx → GHCR push → GitHub Actions Deploy (self-hosted runner)

**의존성 자동 업데이트 (Dependabot)**:
- 레포별 `.github/dependabot.yml` 개별 설정 (5개 독립 레포)
- 에코시스템: aaa-infra(`docker-compose` + `github-actions`), Java 서비스(`gradle`), aaa-analyzer(`uv`)
- 스케줄: `weekly`, 4개 레포 모든 에코시스템 매주 토요일 04:10 KST 통일 (일괄 검토, ADR-005 2026-12 개정)
- 커밋 접두어(서비스 레포): aaa-collector·aaa-notifier `gradle`·`docker` = `fix(deps)`(patch 릴리스), aaa-analyzer `uv`·`docker` = `🐛 fix(deps)`, 서비스 3곳 `github-actions` = `chore(ci)`(릴리스 없음). aaa-infra는 접두어를 지정하지 않는다(릴리스 없는 레포)
- aaa-infra 자동 병합: 메이저가 아닌 업데이트는 GitHub App(`aaa-ci-release-bot`) 설치 토큰으로 병합한다. 병합이 main push를 일으켜 CI → Deploy가 이어진다. 이 App은 `main-protection` 룰셋의 bypass actor(`always`)이며, 2026-12-02 시험에서 `status-check` 실패 시 병합되지 않음을 관측했다. 토큰 발급이 실패하면 job이 실패하고 `GITHUB_TOKEN`으로 대체하지 않는다. 서비스 레포 3곳은 `GITHUB_TOKEN` 병합을 유지한다(App 토큰이면 병합마다 즉시 릴리스·재시작)
- aaa-infra 주간 CVE 스캔: `.github/workflows/cve-scan.yml`이 매주 월 17:00 KST(cron `0 8 * * 1`)와 수동 실행으로 compose 서드파티 이미지를 NAS 실행본 digest 기준으로 스캔해 CRITICAL/HIGH 수치를 텔레그램 시스템봇으로 알린다. 이미지는 두 그룹으로 나눈다 — 그룹 A는 DB 이미지(`mysql`·`redis`, 정규화한 저장소 이름으로만 판정하며 정의는 `cve-scan-targets.sh`의 `CST_GROUP_A_REPOS` 한 줄), 그룹 B는 그 밖의 서드파티 이미지다. self-built 이미지와 예외 만료는 그룹과 무관하게 주간 알림에 그대로 남는다
  - 그룹 A는 CD가 재시작하지 않아 조치가 수동이므로 수치·새 빌드 여부는 주간 알림에서 빼고, 그 달 마지막 일요일(KST)을 기준으로 한 월간 보고 메시지로 따로 보낸다. 월간 보고는 기준 일요일 뒤 처음 도는 주간 실행이 보내므로 실행 요일에 의존하지 않는다. 중복은 발송 기록 아티팩트 `cve-group-a-report-YYYY-MM`(보존 62일)으로 막고, 기록을 읽지 못하면 보내되 "중복일 수 있음"을 표시한다. 수동 실행의 `group_a_report` 입력은 `auto`(기본, 발송 기록으로 판정)·`send`(기록을 읽지도 남기지도 않고 발송)·`skip`(발송 안 함)이다
  - 그룹 A는 심각도 필터 없이 스캔해 전 심각도를 CISA KEV 카탈로그(기본 출처 → 미러)와 대조한다. KEV에 등재된 취약점은 다음 주간 실행의 알림 맨 위 `[DB 이미지 — 즉시 확인]` 블록으로 알린다 — 일일 점검을 두지 않으므로 최악 약 8일 늦게 알게 되며, 이 한계를 수용했다. 카탈로그를 받지 못하거나 스캔 결과를 대조하지 못하면 "해당 없음"이 아니라 `[KEV 확인 불가]`로 드러낸다. 주간 알림이 다른 사유로 나가는 주에는 그룹 A 줄이 `KEV 해당 없음(카탈로그 …)` 한 줄이다. 설계 근거: SPEC-INFRA-CVE-SCAN-006
- 서비스 레포 주간 정기 릴리스: `release.yml`의 `schedule`이 금 22:10 ~ 토 17:10 KST 매시 :10에 발화하고(UTC cron `10 13-23 * * 5`, `10 0-8 * * 6`), 실행 시점의 실제 시각이 토 10:45~13:30 또는 14:15~17:30(KST)일 때만 릴리스한다(그 밖이면 태그 없이 성공 종료, 로그에 `proceed=true|false`). 창은 collector 토요일 작업이 없는 구간과 파이프라인 소요(release 9분·docker 4분·deploy 약 1분)에서 도출했다. GitHub `schedule`은 지연·누락될 수 있어(aaa-infra `cve-scan`은 2026-10-12부터 8주 연속 6.7~12.7시간 지연된 뒤 12-07 예정분이 약 13시간 16분, 12-14 예정분이 20시간 20분(12-15 화 13:20 KST 시작) 늦었고, 2026-12-05 정기 릴리스는 예정 20회 중 레포당 4회 발화) 창 안 발화가 없는 주는 다음 정기·수동·push 실행의 릴리스로 이월된다. 상세: ADR-005 §1
- 병합된 Dependabot 브랜치 정리: `Delete Merged Dependabot Branches`(`.github/workflows/delete-merged-branch.yml`)를 4개 레포에 같은 파일로 두고 매주 토요일 06:10 KST(금 21:10 UTC)에 실행한다(`schedule` + `workflow_dispatch`, 수동 기본 `dry_run=true`). `dependabot/` 접두어 브랜치 중 (a) 같은 레포의 병합 PR이 있고 (b) 브랜치 끝이 그 PR head와 같고 (c) base로 쓰는 열린 PR이 없고 (d) head로 쓰는 열린 PR이 없고 (e) 병합 PR 작성자가 `dependabot[bot]`인 것만 지운다. 배경은 `GITHUB_TOKEN` 병합에서 기본 삭제가 동작하지 않을 것이라는 **가설**이다(2026-12-10 측정: `GITHUB_TOKEN` 병합 90건 중 `github-actions[bot]`의 삭제 0건, Dependabot 자체 정리 후 22건 잔류). aaa-infra는 App 토큰 병합이라 이 사본은 안전망이다. 상세: ADR-005 §1
- Dependabot Security Updates: 즉시 활성화 (CVE 감지 시 자동 PR)
- 역할 분담: GitHub Actions Deploy = GHCR 빌드 앱 서비스 자동 배포, Dependabot = 인프라 이미지 + 라이브러리 의존성 PR 관리
- ignore 정책 (`docker-compose` 에코시스템):
  - MySQL(`mysql`): 메이저/마이너 업그레이드 ignore → 패치만 자동 PR. 8.4 LTS 고정 정책, 스키마 호환성 검토 후 수동 진행
  - Redis(`redis`): 메이저 업그레이드 ignore → 마이너·패치 자동 PR. Streams API 등 주요 변경 동반 시 수동 검토

**GitHub Actions 환경 설정**:

GitHub → {repo} → Settings → Secrets and variables → Actions 에서 등록.

Repository Variables:

| 변수명 | 설명 | 예시값 |
|--------|------|--------|
| `AAA_INFRA_DIR` | NAS에서 aaa-infra docker-compose 디렉토리 절대 경로 | `/volume1/docker/aaa-infra` |

Repository Secrets:

| 시크릿명 | 설명 | 발급 방법 |
|----------|------|-----------|
| `TELEGRAM_SYSTEM_BOT_TOKEN` | 시스템봇 토큰(현 `@aaa_notifier_bot`, 표시이름 AAA System). CD 배포 실패 알림 + SPEC-COLLECTOR-OBSV-001 수집정상성 알림에 사용. notifier 장애 포함 모든 시스템 경보는 vmalert가 이 토큰으로 발송 | BotFather → `/newbot` 명령으로 발급 |
| `TELEGRAM_OPERATOR_CHAT_ID` | 운영자 수신 chat ID. 1:1 DM이라 운영자 user id와 동일 — 봇 무관, 매매봇도 재사용 | `@userinfobot` 또는 Bot API `getUpdates`로 확인 |

### 10.3 Docker Compose 구성

**NAS 운영 환경 서비스 목록**

| 서비스 | 이미지 소스 | 포트 (내부) |
|--------|------------|-------------|
| aaa-collector | GHCR | 8080 |
| aaa-analyzer | GHCR | - |
| aaa-notifier | GHCR | - |
| aaa-trader | GHCR | - |
| mysql | Docker Hub (mysql:8.4) | 3306 |
| redis | Docker Hub (redis:8.12) | 6379 |

**Docker 네트워크**:
- `aaa-network` 네트워크: MySQL, Redis, 전체 애플리케이션 서비스 (collector, analyzer, notifier, trader)
- MySQL(3306), Redis(6379) 포트는 호스트에 바인딩하지 않음 (`expose`만 사용, `ports` 미사용)
- 서브넷 고정(`172.20.0.0/24`) 이유:
  1. Docker 기본 브리지(`docker0`)는 `172.17.0.0/16`, Compose 자동 할당은 `172.17~19.x.x`부터 시작. `172.20.x.x`로 명시 지정하여 충돌 방지
  2. NAS에서 여러 Docker Compose 스택 공존 시 자동 할당끼리 서브넷이 겹쳐 라우팅이 무음 실패할 수 있음. 고정으로 예측 가능성 확보
  3. 재시작 후에도 서브넷 불변이므로 호스트 방화벽(iptables) 규칙이 깨지지 않음
  - `/24` 선택: 현재 ~6개 컨테이너 대비 254 호스트로 충분. 향후 스택 추가 시 `172.21.0.0/24` 이후 대역 사용

**서비스별 JVM 메모리 제한 (32GB 기준)**

| 서비스 | `-Xms` | `-Xmx` | `MaxMetaspaceSize` | `MaxDirectMemorySize` | 컨테이너 limit | 비고 |
|--------|--------|--------|--------------------|-----------------------|----------------|------|
| aaa-collector | 128m | 512m | 192m | 64m | 1G | WebSocket 5세션 + REST 배치 + 백필, 힙 압력 중~높. RAM 32GB 업그레이드(#119, 2026-07-25)로 30일 실측 JVM 총사용 피크(~560MiB) + 성장 마진 반영해 상향 |
| aaa-analyzer | - | - | - | - | **400MB**(ANALYZER-INFER-001 M8, 2026-09-13 확정 — 종전 500MB 표기는 아래 실측 확정값 미반영 잔재였다. 실제 `docker-compose.yml` 배포 limit(400MB)이 맞다) | Python 프로세스, JVM 없음. 시장별 완결형 자식 프로세스가 그 시장의 활성 horizon 모델만 적재(도메스틱: D60만 활성=4개, 해외: D20+D60 활성=8개 — "모델 8개 상시 적재"는 해외 worst case를 가리킨다). **peak RSS 실측 확정**: NAS 프로덕션 컨테이너에서 `python3 -m analyzer.inference` 자식과 동일한 임포트 그래프(pandas/numpy/sqlalchemy/redis + `analyzer.inference` 모듈 트리 + lightgbm/xgboost)로 실제 활성 챔피언 모델(trained_date 2026-09-05)을 로드해 `resource.getrusage().ru_maxrss` 측정(`tracemalloc`은 이 대상에 무효 — booster 실체가 C++ 힙에 있어 Python 할당자 추적기가 보지 못함, ~40배 과소보고를 실측 확인) — domestic(D60, 모델 4개) **259.39MiB**, overseas(D20+D60, 모델 8개, worst case) **272.52MiB**. 400MB limit 대비 약 32% 마진 |
| aaa-notifier | 64m | 192m | 128m | 64m | 400MB[^notifier-limit] | 틱 구독 + 6단계 필터, 재처리 급증 대비 |
| aaa-trader | 64m | 128m | 128m | 32m | 450MB | I/O 위주 극저부하, 동시 주문 사실상 1건 |

[^notifier-limit]: 실제 `docker-compose.yml` 값은 이전부터 항상 400MB였다(과거 이 표의 600MB 기재가 오기 — 이번 #119 정리 시 정합화). notifier는 Phase 3 스캐폴딩 단계(DB 미접속, 실 워크로드 없음)라 JVM 플래그·컨테이너 limit 모두 실제 Phase 3 배포 시 실측 후 재조정 예정(`docker-compose.yml`의 "실측 후 조정" 주석과 동일 기조) — RAM 32GB 업그레이드와 무관하게 현 단계에서는 값을 변경하지 않는다.

**메모리 예산 (실제 운영 스택 기준, `docker-compose.yml` 전 서비스 합산, 2026-07-26 #119 재산정, 2026-11-11 cadvisor 512MB 반영)**

| 구성 요소 | 컨테이너 limit |
|-----------|---------|
| mysql | 1,536MB (1.5G) |
| redis | 256MB |
| collector | 1,024MB (1G) |
| analyzer | 400MB |
| notifier | 400MB |
| victoriametrics | 512MB |
| vmalert | 96MB |
| alertmanager | 96MB |
| victorialogs | 128MB |
| vector | 128MB |
| node-exporter | 48MB |
| cadvisor | 512MB |
| **합계** | **5,136MB (15.7%, 32,768MB 기준)** |
| **여유** | **27,632MB (84.3%)** |

위 표는 각 컨테이너의 `deploy.resources.limits.memory` 설정값(상한)의 합산이며 실측 RSS 합이 아니다 — 실제 사용량은 대부분 limit 대비 크게 낮다(2026-07-26 `docker stats` 실측: collector 681Mi/800M 등, RAM 32GB 업그레이드 근거 자료 참조). trader는 아직 `docker-compose.yml`에 없어 이 합산에서 제외했다(위 JVM 표의 trader 행은 향후 설계값).

Redis 컨테이너 limit = `maxmemory` × 2: AOF rewrite 시 `fork()` → Copy-on-Write로 최악의 경우 데이터 메모리의 2배 소비. fragmentation, output buffer 오버헤드 포함.

배분 순서: (1) OS/DB 오버헤드 확보 → (2) 서비스별 JVM 힙 배분 → (3) 나머지를 ML 추론 캐시(6.2절)에 할당. GC는 G1GC(Java 21 기본값) 사용.

**컨테이너 헬스체크**:
- 모든 서비스 컨테이너에 `healthcheck` 설정 (Spring Boot: `/actuator/health`, FastAPI: `/health`)
  - 예외: `victorialogs`는 v1.52.0부터 distroless 이미지라 셸·`wget`이 없어 healthcheck를 두지 않는다. 생존 감시는 vmalert `VictorialogsDown` 알람이 대신한다(SPEC-OBSV-VLOGS-HEALTH-001)
- 헬스체크 실패 시 `restart: unless-stopped` 정책으로 자동 재시작
- 역할: 인프라 계층 감시 (컨테이너 크래시, JVM 무응답 자동 복구)
- [TBD - Phase 1 구현 시] Spring Boot Actuator는 `health`만 노출 (`management.endpoints.web.exposure.include=health`), FastAPI `/docs`·`/redoc`는 프로덕션 비활성화

**컨테이너 UID 정책**:
- DB 서비스 (MySQL, Redis): 공식 이미지 내부 프로세스 UID **999** 사용
- 앱 서비스: 모든 앱 서비스는 UID **1004**로 비루트 유저를 생성하여 실행
  - Java 서비스 (collector, notifier, trader): Alpine 기반 — `adduser -u 1004`
  - Python 서비스 (analyzer): 베이스 이미지에 따라 유저 생성 명령이 다름 — [TBD Phase 2 착수 시]
  - DB 서비스 UID(999)와 분리하여 파일 시스템 권한 충돌 방지. 1000~1003은 Linux 기본 시스템 유저 범위와 겹칠 수 있어 회피
  - `init-nas.sh`의 호스트 디렉토리 `chown`과 각 서비스 Dockerfile의 UID 값은 반드시 일치해야 한다
  - 하드닝 조치 전체 목록: [ADR-012](ADR/ADR-012-docker-base-image-alpine.md) 참조

### 10.4 모니터링 전략

| Phase | 방법 | 이유 |
|-------|------|------|
| Phase 1~2 | Redis 카운터 | notifier 미구현으로 텔레그램 미지원 |
| Phase 3~4 | Redis 카운터 + 텔레그램 일일 리포트 | notifier 구현 후 발송 가능 |

**일일 리포트 포함 항목 (Phase 1~2)**:
- 수집 누락률 (Redis 카운터 기반)
- Fallback 전환 내역 및 횟수
- 자동 복구 횟수 요약
- ML 신호 생성 건수 및 등급 분포

**실시간 수집 상태 감시 (Phase 1)**:
- 수집 정상 여부를 Redis 카운터(마지막 수집 타임스탬프 또는 분당 수집 건수)로 추적
- 장중 [TBD]분 이상 수집 건수가 0이면 Alertmanager OBSV-001 경보
- 구현 방식: `@Scheduled` cron으로 주기적 카운터 점검 (별도 Watchdog 프로세스 불필요)
- 역할: 비즈니스 계층 감시 (프로세스는 정상이나 수집이 멈춘 침묵 장애 감지)

**로그 수집 스택 (SPEC-OBSV-LOGS-001)**:

| 항목 | 내용 |
|------|------|
| 수집 에이전트 | Vector 0.56.0 (collector JSON ECS `.log` tail, `*.gz` 제외) |
| 로그 저장소 | VictoriaLogs v1.53.0 (90일 보존, `/victoria-logs-data`). distroless 이미지라 healthcheck 없음 — vmalert `VictorialogsDown`으로 외부 감시 |
| 수집 범위 | collector 한정 (mysql/redis 제외 — 결정 C) |
| 조회 | SSH 터널 → VMUI/LogsQL (`http://localhost:9428/select/vmui/`) |
| 메트릭 스택과 관계 | 독립 (VM/vmalert/AM 변경 없음) |
| ADR | ADR-029 로그 스택 선택 |

### 10.5 자원 모니터링 임계값 (NAS)

| 자원 | 1단계 경고 | 2단계 경고 | 3단계 (위험) |
|------|-----------|-----------|------------|
| 디스크 사용률 | 70% | 80% | 90% |
| RAM 사용률 | 70% | 80% | 90% |
| CPU 사용률 (5분 이동평균) | 70% | 85% | 90% |

- **디스크**: SSD write amplification 80% 초과 시 심화. 90% 초과 시 MySQL 쓰기 실패 위험
- **CPU**: 순간 스파이크(배치+추론 겹침)는 정상. 5분 이동평균 기준으로 지속 고부하만 감지
- **VictoriaLogs 디스크 (HDD volume2)**: 90일 `-retentionPeriod` 보수 추정 상한 ~150GB (ADR-011 30일/50GB raw gz cap 근거 × 3). NAS HDD volume2 실측 여유 9.7TB(33% 사용, 2026-06-25) 대비 ~1.5% — 현재 충분. 90일 실측 점유가 추정을 크게 벗어나면 retention 단축 또는 `-retention.maxDiskSpaceUsageBytes` 도입 검토(DP6, ADR-029).

### 10.6 데이터 백업 정책

> SPEC-INFRA-DB-BACKUP-001로 구현 완료(REQ-DOC-001). 이전 버전의 `[TBD]`
> 저장 위치·주 1회 주기·4주 보관 정책은 아래 표로 대체됐다.

| 항목 | 정책 |
|------|------|
| 대상 | MySQL 전체 데이터베이스 |
| 방식 | mysqldump (`--single-transaction --source-data=2`) + binlog PITR |
| 실행 주기 | 매일 05:00 KST(풀 덤프) + 매시 5분(binlog 아카이브, `OnCalendar=*-*-* *:05:00`) |
| 보존 정책 | GFS(Grandfather-Father-Son) — 일간 7 / 주간 4(일요일) / 월간 6(매월 1일) |
| 저장 위치 | `${AAA_HDD_BASE}/backups/mysql/`(풀 덤프) + `${AAA_HDD_BASE}/backups/mysql/binlog/`(binlog 아카이브). 백업 디렉토리 권한: `chmod 700`, 파일 권한: `chmod 600` |
| 오프사이트 백업 | 도입하지 않음(사용자 확정, 향후 후보로만 기록 — Backblaze B2 등) |
| 실패 시 처리 | 즉시 Telegram 알림(`telegram_notify`) + 데드맨 알림(vmalert, mode="full" 28시간 / mode="binlog" 6시간 무갱신 시 발화) |
| 복원 검증 | 월 1회 자동 복원 드릴(`aaa-backup-restore-drill.timer`, 매월 1일 05:30 KST) — throwaway `mysql:8.4` 컨테이너에 최신 덤프를 복원해 테이블 수·핵심 테이블 행 수·`MAX(trade_date)` 신선도 검증 후 폐기 |

**binlog 설정**:
- `binlog_expire_logs_seconds`: 2592000 (30일, MySQL 8.4 기본값)
- `max_binlog_size`: 1GB (기본값)
- 복구 방법: mysqldump 복원 후 해당 시점 이후 binlog를 `mysqlbinlog`로 재실행 (PITR) — 상세 절차·시간대 함정·`mysqlbinlog` 온디맨드 확보(`aaa-mysql` 컨테이너에 부재) 절차는 [`docs/RUNBOOK-mysql-pitr.md`](RUNBOOK-mysql-pitr.md) 참조

---

## 11. 성능 지표 측정

### 11.1 Phase별 핵심 지표

> 목표 수치는 [PRD 3절](PRD.md#3-성공-지표-success-metrics) 참조. 이 절은 측정 방법만 정의한다.

**Phase 1 (Collector)**

| 지표 | 측정 방법 |
|------|-----------|
| 수집 누락률 | Redis 카운터: 예상 수집 건수 vs 실제 수집 건수 |
| 수집 지연 | 체결 시간 vs Redis 적재 시간 차이 기록 |
| Fallback 동작 | Fallback 전환 시 Redis 카운터 증가 |

**Phase 2 (Analyzer)**

| 지표 | 측정 방법 |
|------|-----------|
| 등급 확정 지연 | 일봉 수집 완료 이벤트 → 전 종목 신호+밴드 확정 시간 차이 (밴드 스윕 포함, 2026-07-05 개정) |
| 방향 적중률 | 예측 방향 vs 실제 N일 후 방향 비교 |
| IC / Rank IC | score vs 실현 수익률의 (순위)상관 (2026-07-05 추가, [ADR-033]) |
| Precision | TP / (TP + FP), 매수/매도 방향별 각각 산출 (파생 등급 기준) |
| 샤프 비율 | 모델 기반 전략 샤프 비율 vs 단순 매수보유 샤프 비율 비교 (백테스트) |

**Phase 3 (Notifier)**

| 지표 | 측정 방법 |
|------|-----------|
| STRONG 알림 지연 | 타이밍 조건 충족(장중 유효 등급 전환 확정 틱) → 텔레그램 발송 시간 차이 (2026-07-05 개정 — 틱 구동·밴드 설계와 정합. 종전 "신호 수신 →"은 장외 배치 신호와 장중 발송 사이 간격이 측정에 섞이는 오류) |
| 필터 오작동 | 차단했어야 할 알림 통과 건수 수동 검증 |
| 일일 리포트 발송 | 발송 성공 로그 |

**Phase 4 (Trader)**

| 지표 | 측정 방법 |
|------|-----------|
| 주문 처리 지연 | 텔레그램 명령 수신 → KIS API 호출 시간 차이 |
| 주문 실패 알림 | 실패 이벤트 → 알림 발송 로그 |

### 11.2 측정 인프라

**Phase 1~2: Redis 카운터 방식**

```
카운터 Key: 5.3절 Redis 카운터 Key 패턴 참조
저장소:     Redis (일별 Key, 자동 만료)
흐름:       이벤트 발생 → 해당 Key increment → 일일 리포트 시 조회 → 텔레그램 발송
```

---

## 12. 보안

이 절은 각 절에 분산된 보안 관련 설계를 한 곳에서 참조하기 위한 인덱스다.

| 영역 | 참조 위치 | 핵심 내용 |
|------|-----------|-----------|
| 로그 마스킹 | 2.3절 공통 규칙 | 민감 정보 종류별 마스킹 처리 후 출력 |
| 시크릿 관리 | 3.8절 시크릿 보호 | `.env` 공통+서비스별 분리, chmod 600, pre-commit hook, `.env.example` 혼합형 관리 |
| MySQL 접근 | 4절 접근 보안 | 서비스별 전용 사용자, INSERT-ONLY 감사 로그, root 원격 접속 금지 |
| Redis 접근 | 5절 접근 보안 | ACL 기반 인증(aclfile), 위험 명령어 차단(-@dangerous), 호스트 바인딩 금지 |
| SSH 접근 | 6.2절 SSH 보안 최소 조치 | 전역 비밀번호 인증 의도적 유지(NAS 웹 UI 터미널 의존), 자동화 계정은 개별 공개키 강제, Ed25519, passphrase 설정 |
| 모델 파일 | 6.2절 모델 파일 관리 | 네이티브 포맷만 사용, 역직렬화 위험 포맷 금지 |
| 주문 안전 한도 | 9.2절 Safety Limits | 단일 주문 최대 금액, 일일 총 주문 한도 |
| 주문 권한 | 9.3절 권한 제어 | Telegram User ID 화이트리스트, trader 단독 검사 |
| Docker 네트워크 | 10.3절 Docker 네트워크 | aaa-network 분리, DB/Redis 호스트 바인딩 금지 |
| Actuator 노출 | 10.3절 헬스체크 | health만 노출, Swagger UI 프로덕션 비활성화 |

**Phase별 보안 [TBD] 항목**:

| Phase | 참조 위치 | 내용 |
|-------|-----------|------|
| Phase 1 | 10.3절 | Actuator 엔드포인트 제한, FastAPI docs 비활성화 |
| Phase 2 | 6.2절 | MacBook → NAS 접속 보안: **확정** — SSH 로컬 포트포워딩 터널 + `trainer` SELECT-only 전용 계정 (analyzer 설계 [D-19], 2026-07-04) |
| Phase 3 | 1.4절 | 봇 토큰 유출 시 대응 절차 |
| Phase 4 | 9.3절 | 2차 인증 메커니즘, 명령 입력값 검증 |


---

*최종 업데이트: 2026-07-04 (analyzer Phase 2 설계 결정 반영 — 5.1/6.1/6.2/6.3/6.4/8.5/12절)*
