#!/usr/bin/env bash
# ==============================================================================
# [파일 목적]
# 학습자가 `01-broken-scenarios.yaml`의 3가지 장애 미션을 모두 스스로 해결했는지
# 자동으로 채점해 주는 CKA 모의고사 채점 스크립트입니다.
# ==============================================================================

set -uo pipefail

NS="vibe-troubleshooting"
PASS_COUNT=0

echo "=================================================================="
echo " 🩺 [Module 8] CKA 트러블슈팅 모의고사 자동 채점 시작"
echo "=================================================================="

# ------------------------------------------------------------------------------
# 미션 1 채점: broken-scheduler-app 파드가 Running 상태인가?
# ------------------------------------------------------------------------------
M1_STATUS=$(kubectl get pods -n "${NS}" -l app=broken-scheduler-app -o jsonpath='{.items[0].status.phase}' 2>/dev/null || echo "NotFound")
if [ "${M1_STATUS}" = "Running" ]; then
  echo "✅ [미션 1 통과] broken-scheduler-app 파드가 정상 스케줄링되어 Running 상태입니다!"
  PASS_COUNT=$((PASS_COUNT + 1))
else
  echo "❌ [미션 1 미해결] broken-scheduler-app 상태: ${M1_STATUS} (힌트: nodeSelector 라벨을 확인하세요)"
fi

# ------------------------------------------------------------------------------
# 미션 2 채점: broken-crash-app 파드가 Ready(1/1) 및 Running 상태인가?
# ------------------------------------------------------------------------------
M2_READY=$(kubectl get pods -n "${NS}" -l app=broken-crash-app -o jsonpath='{.items[0].status.containerStatuses[0].ready}' 2>/dev/null || echo "false")
if [ "${M2_READY}" = "true" ]; then
  echo "✅ [미션 2 통과] broken-crash-app 파드의 이미지와 명령어가 수정되어 Ready(1/1) 상태입니다!"
  PASS_COUNT=$((PASS_COUNT + 1))
else
  echo "❌ [미션 2 미해결] broken-crash-app Ready 상태: ${M2_READY} (힌트: image 태그와 command의 sleeeeep 오타를 확인하세요)"
fi

# ------------------------------------------------------------------------------
# 미션 3 채점: broken-web-service의 Endpoint가 연결되고 실제 HTTP 응답이 오는가?
# ------------------------------------------------------------------------------
M3_EP=$(kubectl get endpoints -n "${NS}" broken-web-service -o jsonpath='{.subsets[0].addresses[0].ip}' 2>/dev/null || echo "")
if [ -n "${M3_EP}" ]; then
  HTTP_RES=$(kubectl run grader-curl --image=busybox:1.36 --rm -i --restart=Never -n "${NS}" -- \
    wget -qO- --timeout=3 http://broken-web-service 2>/dev/null || echo "FAIL")
  if echo "${HTTP_RES}" | grep -q "Mission 3 Clear"; then
    echo "✅ [미션 3 통과] broken-web-service 응답 확인 완료: '${HTTP_RES}'"
    PASS_COUNT=$((PASS_COUNT + 1))
  else
    echo "❌ [미션 3 부분 미해결] Endpoint(${M3_EP})는 연결되었으나 포트(targetPort: 8080) 응답이 실패했습니다."
  fi
else
  echo "❌ [미션 3 미해결] broken-web-service의 Endpoint가 비어 있습니다! (힌트: selector 라벨과 targetPort를 확인하세요)"
fi

echo "=================================================================="
echo " 🏆 최종 점수: ${PASS_COUNT} / 3 미션 클리어!"
echo "=================================================================="
if [ "${PASS_COUNT}" -eq 3 ]; then
  echo "🎉 축하합니다! Phase 1 (Kubernetes & CKA 핵심 과정)을 모두 마스터하셨습니다!"
fi
