#!/usr/bin/env bash
# ==============================================================================
# [파일 목적]
# CKA 시험에서 100% 출제되는 **`etcd` 스냅샷 백업(Snapshot Save) 및 상태 검증(Snapshot Status)**을
# 현재 실행 중인 `vibe-cluster`에서 무중단으로 실습하고 검증하는 쉘 스크립트입니다.
#
# [왜 etcd 백업에 3개의 인증서 파일 경로가 필요한가? (mTLS 원리)]
# - `etcd`는 클러스터의 모든 데이터(Secret 암호 포함)를 담고 있는 심장부이므로,
#   아무나 `127.0.0.1:2379` 포트로 접속해 데이터를 빼가지 못하도록 **상호 TLS(mTLS)** 인증을 강제합니다.
# - 따라서 `etcdctl` 클라이언트가 `etcd` 서버에 명령을 내릴 때는 반드시 아래 3가지를 제시해야 합니다:
#   1) `--cacert`: "내가 접속하려는 etcd 서버가 진짜 우리 클러스터의 서버가 맞는지" 검증할 CA 기관 인증서
#   2) `--cert`: "나(etcdctl)는 허가받은 관리자 클라이언트다"라고 증명할 클라이언트(서버 겸용) 인증서
#   3) `--key`: 위 `--cert` 인증서의 짝이 되는 비공개 개인키(Private Key)
#
# [CKA 시험장 치트키: 인증서 경로를 외울 필요가 전혀 없습니다!]
# 시험장에서 경로가 기억나지 않으면 마스터 노드의 `/etc/kubernetes/manifests/etcd.yaml` 파일을 열어
# 아래 3줄을 그대로 복사해서 쓰면 됩니다:
#   - `--trusted-ca-file` -> `--cacert=/etc/kubernetes/pki/etcd/ca.crt`
#   - `--cert-file`       -> `--cert=/etc/kubernetes/pki/etcd/server.crt`
#   - `--key-file`        -> `--key=/etc/kubernetes/pki/etcd/server.key`
# ==============================================================================

set -euo pipefail

SNAPSHOT_PATH="/var/lib/etcd/vibe-snapshot.db"

echo "=================================================================="
echo " [1/3] Static Pod 매니페스트(/etc/kubernetes/manifests/etcd.yaml)에서"
echo "       etcd 인증서 경로 및 엔드포인트 자동 추출 확인"
echo "=================================================================="
docker exec vibe-cluster-control-plane grep -E "cert-file|key-file|trusted-ca-file|listen-client-urls" /etc/kubernetes/manifests/etcd.yaml

echo ""
echo "=================================================================="
echo " [2/3] etcdctl snapshot save 실행 (저장 위치: ${SNAPSHOT_PATH})"
echo "       (/var/lib/etcd는 마스터 노드 호스트와 etcd 파드가 공유하는 볼륨입니다)"
echo "=================================================================="
kubectl exec -n kube-system etcd-vibe-cluster-control-plane -- \
  etcdctl --endpoints=https://127.0.0.1:2379 \
  --cacert=/etc/kubernetes/pki/etcd/ca.crt \
  --cert=/etc/kubernetes/pki/etcd/server.crt \
  --key=/etc/kubernetes/pki/etcd/server.key \
  snapshot save "${SNAPSHOT_PATH}"

echo ""
echo "=================================================================="
echo " [3/3] 생성된 스냅샷 무결성 및 메타데이터(Revision, Total Keys) 검증"
echo "       (주의: etcd 3.6/3.7+ 부터는 로컬 파일 검증/복구 시 etcdctl 대신 'etcdutl'을 사용합니다!)"
echo "=================================================================="
kubectl exec -n kube-system etcd-vibe-cluster-control-plane -- \
  etcdutl snapshot status "${SNAPSHOT_PATH}" -w table

echo ""
echo "✅ 마스터 노드 호스트 디스크(/var/lib/etcd)에 백업 파일이 실제 존재하는지 확인:"
docker exec vibe-cluster-control-plane ls -lh "${SNAPSHOT_PATH}"
