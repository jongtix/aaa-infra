#!/usr/bin/env bash
# SPEC-INFRA-CICD-004 M3b 실패 경로 시험용 파일 — 일부러 shellcheck를 실패시킨다(닫히지 않은 if).
# 어떤 스크립트도 이 파일을 source하거나 실행하지 않는다. 병합되면 즉시 되돌린다.
if true; then
  echo "m3b probe"
