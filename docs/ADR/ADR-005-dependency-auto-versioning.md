# ADR-005: 의존성 자동 업데이트 및 자동 버저닝 전략

- **상태**: 승인
- **일자**: 2026-03-02
- **관련 문서**: [TECHSPEC 10.2절 — CI/CD 파이프라인](../TECHSPEC.md#102-cicd-파이프라인)

---

## 맥락

Phase 0 CI/CD 파이프라인에서 의존성 업데이트와 버전 관리 자동화가 필요하다.

AAA는 5개 독립 레포로 구성된 MSA 시스템이며, 각 레포가 서로 다른 에코시스템(Gradle, uv, Docker Compose)의 의존성을 갖는다. 1인 프로젝트에서 이를 수동으로 관리하면 업데이트 누락과 보안 취약점 방치 위험이 있다.

또한 릴리스 버전 결정과 Docker 이미지 태깅을 수동으로 처리하면 버전 불일치와 배포 오류가 발생할 수 있다.

---

## 결정

### 1. Dependabot — 의존성 자동 업데이트

레포별 `.github/dependabot.yml` 개별 설정으로 의존성 업데이트 PR을 자동 생성한다.

- 에코시스템: `docker-compose`(aaa-infra), `gradle`(Java 서비스)[^1], `uv`(aaa-analyzer), `github-actions`(전체)
- 스케줄: `weekly`, 4개 레포의 모든 에코시스템을 매주 토요일 04:10 KST로 통일 — 1인 프로젝트 특성상 요일 분산보다 일괄 검토가 유리 (2026-12 개정)
- Security Updates: 즉시 활성화 (CVE 감지 시 자동 PR)
- 커밋 접두어(서비스 레포): 접두어가 릴리스 여부를 정한다. 의존성 업데이트가 병합만 되고 배포되지 않는 상태를 없애기 위해 다음과 같이 둔다.
  - aaa-collector·aaa-notifier: `gradle`·`docker` = `fix(deps)`(patch 릴리스), `github-actions` = `chore(ci)`(릴리스 없음)
  - aaa-analyzer: `uv`·`docker` = `🐛 fix(deps)`(python-semantic-release `emoji` 파서가 patch로 분류하고 커밋 gitmoji 게이트를 통과), `github-actions` = `chore(ci)`
  - aaa-infra: 접두어를 지정하지 않는다(릴리스가 없는 레포)
- aaa-infra 자동 병합: 메이저가 아닌 업데이트는 GitHub App(`aaa-ci-release-bot`) 설치 토큰으로 병합한다. `GITHUB_TOKEN`으로 일으킨 이벤트는 새 워크플로 실행을 만들지 않아 병합 뒤 CI·Deploy가 이어지지 않기 때문이다. 이 App은 `main-protection` 룰셋의 bypass actor(`always`)다. 그래서 `status-check`와 무관하게 병합할 수 있다고 가정할 수 있지만, 2026-12-02 시험에서 `status-check`가 실패하면 병합되지 않고 열린 채 남는 것을 관측했다(실패 확정 뒤 10분 관측). 발급이 실패하면 job이 실패하고 `GITHUB_TOKEN`으로 대체하지 않는다.
- 서비스 레포 자동 병합: `GITHUB_TOKEN`을 유지한다. App 토큰으로 바꾸면 병합마다 즉시 릴리스·재시작이 일어나 아래 주간 정기 릴리스와 충돌한다.

#### 서비스 레포 주간 정기 릴리스

Dependabot이 토요일 새벽에 병합한 변경은 `GITHUB_TOKEN` 병합이라 main push 워크플로를 시작하지 않는다. 그래서 aaa-collector·aaa-analyzer·aaa-notifier의 `release.yml`에 정기 실행을 추가해 그 주 변경을 한 번에 릴리스한다(평일 push 릴리스는 그대로).

- 발화: GitHub Actions `schedule`, 금 22:10 ~ 토 17:10 KST 매시 :10 (UTC cron `10 13-23 * * 5`, `10 0-8 * * 6`) + 수동 실행
- 허용 창: 정기 실행은 시작 시점의 실제 시각(KST)을 읽어 토 10:45~13:30 또는 14:15~17:30일 때만 릴리스를 진행하고, 그 밖이면 태그 없이 성공으로 끝난다. 판정은 실행 로그의 `proceed=true|false` 줄에 남는다. push·수동 실행에는 적용하지 않는다.
- 창의 도출 근거: aaa-collector 토요일 로그(2026-11-21, 11-28)에서 작업이 없는 구간이 10:34~14:00과 14:01~18:00이다. 파이프라인(release → docker → deploy)의 최근 성공 5회 최댓값은 release 9분, docker 4분, deploy 보통 약 1분이다. 재시작이 앞선 작업이 끝난 뒤 10분 이상 지나서 시작하고 다음 작업 30분 전에 끝나도록 창을 잡았다.
- `schedule` 지연: GitHub `schedule`은 예정 시각에 시작된다고 믿을 수 없다. aaa-infra `cve-scan`은 2026-10-12부터 8주 연속 6.7~12.7시간 지연됐고, 이후에도 12-07 예정분이 약 13시간 16분, 12-14 예정분이 20시간 20분(12-15 화 13:20 KST 시작) 늦었다. 정기 릴리스의 첫 관측 주(2026-12-05)에는 예정 20회 중 레포당 4회만 발화했다. 그래서 매시 발화 + 시점 판정 방식을 쓴다. 창 안에서 한 번도 발화하지 않은 주는 다음 정기 실행·수동 실행·push 실행의 릴리스로 이월되고, 병합된 변경이 사라지지는 않는다.

#### 병합된 Dependabot 브랜치 정리

서비스 레포 3곳은 `GITHUB_TOKEN`으로 병합하는데, 병합이 끝난 `dependabot/` 브랜치가 일부 남는다. 4개 레포 모두 저장소 설정 `delete_branch_on_merge`는 켜져 있다.

- 측정(2026-12-10): Dependabot PR 병합 100건의 이벤트를 집계했다. `GITHUB_TOKEN` 병합 90건 중 `github-actions[bot]`이 브랜치를 지운 것은 0건이었고, Dependabot이 스스로 지운 68건(병합 약 9초 뒤)을 빼면 22건(약 24%)이 남았다. 그 22건은 2026-12-10에 수동으로 지웠다.
- 가설: `GITHUB_TOKEN`으로 병합하면 GitHub 기본 기능(delete-on-merge)이 동작하지 않는다. 0/90 관측과 커뮤니티 보고, 이전 조사에 기반한 가설이며 GitHub 공식 문서에는 적혀 있지 않다. 남는 22건이 Dependabot 자체 정리가 일어나지 않은 경우인 이유는 알 수 없다.
- 대응: `.github/workflows/delete-merged-branch.yml`(이름 `Delete Merged Dependabot Branches`)을 4개 레포에 같은 파일로 두고, 매주 토요일 06:10 KST(금 21:10 UTC)에 실행한다. 트리거는 `schedule`과 `workflow_dispatch`뿐이며 수동 실행의 기본값은 판정만 하는 `dry_run=true`다. `GITHUB_TOKEN` 이벤트는 새 워크플로를 시작하지 않아 `pull_request: closed` 트리거는 쓰지 않았다.
- 삭제 조건: `dependabot/` 접두어 브랜치 중 다음을 모두 만족하는 것만 지운다. (a) 같은 레포에 그 브랜치를 head로 하는 병합 PR이 있다, (b) 브랜치 끝 SHA가 그 PR의 head SHA와 같다, (c) 그 브랜치를 base로 하는 열린 PR이 없다, (d) 그 브랜치를 head로 하는 열린 PR이 없다, (e) 병합 PR 작성자가 `dependabot[bot]`이다. 병합 토큰과 `dependabot-auto-merge.yml`은 바꾸지 않는다.
- aaa-infra 사본: aaa-infra는 App 토큰으로 병합하며 첫 병합(#220)은 기본 기능으로 삭제됐다(관측 1건). 그래서 aaa-infra의 사본은 안전망이다.
- 릴리스·배포: 이 워크플로의 반영과 실행은 서비스 레포에서 새 릴리스를 만들지 않고 aaa-infra에서 서비스를 재생성하지 않는다. 상세: SPEC-INFRA-CICD-005

### 2. semantic-release — 커밋 기반 자동 버저닝

커밋 메시지에서 SemVer를 자동 결정한다: `feat` → minor, `fix`/`perf` → patch, `!` → major. `revert` → patch는 기본 fallback 규칙으로 적용된다. 커스텀 `releaseRules`는 기본 규칙을 대체하지 않고 우선 평가되며, 매칭되지 않으면 기본 규칙이 fallback으로 적용된다.

- Gitmoji + Conventional Commits 하이브리드 형식 지원: `@semantic-release/commit-analyzer`의 커스텀 `headerPattern`으로 `✨ feat(scope): ...` 파싱
- Java 서비스: semantic-release + `gradle-semantic-release-plugin` (`gradle.properties` 버전 자동 업데이트)
- Python 서비스: python-semantic-release + 커스텀 파서 (`pyproject.toml` 버전 자동 업데이트)

### 3. Docker 이미지 태그 — 3중 태그 동시 push

릴리스 시 GHCR에 3가지 태그를 동시 push한다:

- `:v1.2.3` — 불변 태그, 롤백 및 감사 기준점
- `:latest` — Watchtower 폴링 대상
- `:sha-<commit>` — 트레이서빌리티, 디버깅

배포 흐름: main 머지 → semantic-release → Git 태그(v1.2.3) → `on: push: tags` → Docker Buildx → GHCR push → Watchtower 감지

---

## 검토한 대안

### Dependabot vs Renovate

| 항목 | Dependabot | Renovate |
|------|-----------|----------|
| 장점 | GitHub 내장, 설정 간단, Security Updates 자동 | 멀티 레포 중앙 관리, 세밀한 그룹화, 자동 병합 규칙 |
| 단점 | 레포별 개별 설정 필요 | 초기 설정 복잡, 별도 앱 설치 필요 |

**결정**: GitHub 내장 Dependabot으로 시작한다. 5개 레포 규모에서는 개별 설정 부담이 크지 않다. 레포 수 증가 또는 고급 그룹화가 필요해지면 Renovate로 마이그레이션한다.

### semantic-release vs release-please

| 항목 | semantic-release | release-please |
|------|-----------------|----------------|
| 장점 | Gitmoji 커스텀 파서 지원, main 머지 시 즉시 릴리스, 플러그인 생태계 풍부 | Google 유지보수, Manifest 모노레포 지원 |
| 단점 | Node.js 런타임 필요 | Gitmoji 미지원(Issue #2385 미해결), Release PR 수동 머지 필요, FF-only 정책 충돌 |

**결정**: semantic-release를 채택한다. release-please는 Gitmoji를 지원하지 않으며(Issue #2385), Release PR 기반 워크플로우가 FF-only 병합 정책과 충돌한다.

### `semantic-release-gitmoji` 플러그인 vs 커스텀 `headerPattern`

| 항목 | semantic-release-gitmoji | 커스텀 headerPattern |
|------|------------------------|---------------------|
| 장점 | 이모지 기반 버전 결정 자동화 | 기본 commit-analyzer 사용, Conventional Commits type/scope 유지 |
| 단점 | Conventional Commits type/scope 무시, 별도 플러그인 의존 | 정규식 직접 작성 필요 |

**결정**: 커스텀 `headerPattern`을 사용한다. 기본 `@semantic-release/commit-analyzer`에서 정규식만 변경하면 `✨ feat(scope): ...` 형식을 파싱할 수 있으며, Conventional Commits의 type/scope 체계를 그대로 활용할 수 있다.

---

## 결과

[^1]: Gradle 서비스는 Dependabot 감지를 위해 `libs.versions.toml` (Version Catalog)을 사용한다. `gradle.properties` 변수나 `pmd { toolVersion }` 같은 plugin config 방식은 Dependabot이 resolve하지 못한다.

- Dependabot Security Updates를 즉시 활성화한다.
- Dependabot Version Updates는 Phase별 서비스 개발 착수 시 점진적으로 설정한다.
- semantic-release 설정은 첫 번째 서비스(aaa-collector) CI/CD 구축 시 함께 구현한다.
