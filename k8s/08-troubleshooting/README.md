# Module 8: CKA 실전 트러블슈팅 모의고사 (Troubleshooting - 시험 30% 비중)

> **학습 목표**: CKA 시험에서 가장 큰 비중(**30%**)을 차지하는 트러블슈팅 영역을 마스터합니다. 기존 `vibe-lotto` 서비스를 전혀 건드리지 않는 별도의 격리된 시험장 네임스페이스(`vibe-troubleshooting`)에 **의도적으로 고장 낸 3가지 워크로드/네트워크 장애**를 배포하고, 체계적인 진단 명령어로 원인을 찾아 복구한 뒤 자동 채점 스크립트(`02-verify-fixes.sh`)로 만점을 받아봅니다!

---

## 1. CKA 트러블슈팅 4대 황금 의사결정 트리 (Decision Tree)

시험장에서 파드나 서비스가 안 될 때 당황하지 않고 아래 순서대로 명령어를 치면 100% 원인이 나옵니다:

```mermaid
flowchart TB
    Start["🚨 장애 발생!\n1단계: kubectl get pods -o wide"] --> CheckStatus{"파드 STATUS가 무엇인가?"}

    CheckStatus -->|"Pending"| Pending["🔍 스케줄링 실패!\n명령어: kubectl describe pod <이름>\n확인할 것:\n1) nodeSelector / nodeAffinity 라벨 불일치\n2) 노드에 Taint가 걸려 있는지\n3) CPU/Memory 부족 또는 PVC 미바인딩"]

    CheckStatus -->|"ErrImagePull /\nImagePullBackOff"| Image["🔍 이미지 다운로드 실패!\n명령어: kubectl describe pod <이름>\n확인할 것:\n1) image 이름이나 태그(:typo) 오타\n2) 프라이빗 레지스트리 imagePullSecrets 누락"]

    CheckStatus -->|"CrashLoopBackOff /\nError"| Crash["🔍 컨테이너 시작 직후 죽음!\n명령어: kubectl logs <이름> --previous\n확인할 것:\n1) command / args 실행 명령어 오타\n2) 환경변수/설정 파일 누락\n3) livenessProbe 실패"]

    CheckStatus -->|"Running (1/1) 인데\n접속이 안 됨!"| Net["🔍 Service / Network 장애!\n명령어: kubectl get endpoints <서비스명>\n확인할 것:\n1) ENDPOINTS가 비어있으면 -> Service selector 라벨 오타!\n2) ENDPOINTS는 있는데 안 되면 -> targetPort 번호 불일치 또는 NetworkPolicy 차단!"]
```

---

## 2. 보너스 이론: 워커 노드(`NotReady`) & 컨트롤 플레인 장애 복구법 (CKA 단골)

애플리케이션 파드가 아니라 **클러스터 노드 자체**가 고장 나는 문제도 CKA에 반드시 1~2문제 출제됩니다:

1. **워커 노드가 `NotReady` 상태일 때 (100% `kubelet` 문제!)**:
   - 해당 워커 노드에 접속(`ssh worker-node` 또는 Kind에서는 `docker exec -it vibe-cluster-worker bash`)합니다.
   - `systemctl status kubelet`으로 데몬이 죽어 있는지 확인합니다.
   - `journalctl -u kubelet -n 50`으로 에러 로그를 확인한 뒤(예: `/var/lib/kubelet/config.yaml` 오타 또는 스왑 활성화), 고치고 나서 **`systemctl daemon-reload && systemctl restart kubelet`**을 실행하면 노드가 즉시 `Ready`로 살아납니다!
2. **`kubectl` 명령어가 아예 `Connection refused (6443)`를 뱉을 때 (`Static Pod` 문제!)**:
   - 마스터 노드의 **`/etc/kubernetes/manifests/kube-apiserver.yaml`** (또는 `etcd.yaml`) 파일에 오타(예: `--etcd-servers` 포트 오타, 인증서 경로 오타)가 난 경우입니다.
   - 마스터 노드에 접속해 `/etc/kubernetes/manifests/` 안의 YAML 오타를 고치고 저장하면 `kubelet`이 자동으로 감지해 10초 만에 API 서버를 살려냅니다.

---

## 3. 실전 모의고사 실습: 3개의 고장 난 미션을 복구하라!

### Step 1: 고장 난 시나리오 배포 및 초기 장애 상태 확인
먼저 우리의 격리된 시험장 네임스페이스(`vibe-troubleshooting`)에 장애 시나리오를 배포합니다.

```bash
# 1. 고장 난 3개의 시나리오 배포
kubectl apply -f k8s/08-troubleshooting/01-broken-scenarios.yaml

# 2. 5초 뒤 파드와 서비스, 엔드포인트의 처참한(?) 상태를 확인해 보세요!
kubectl get pods,svc,ep -n vibe-troubleshooting
```
출력 결과를 보면:
- `broken-scheduler-app-...` 파드는 **`Pending`**에서 멈춰 있고,
- `broken-crash-app-...` 파드는 **`ErrImagePull` / `ImagePullBackOff`** 상태이며,
- `broken-web-...` 파드는 `1/1 Running`인데 `endpoints/broken-web-service`는 **`<none>`**(비어 있음!)입니다.

---

### Step 2: 하나씩 진단하고 직접 고쳐보기!
[`k8s/08-troubleshooting/01-broken-scenarios.yaml`](./01-broken-scenarios.yaml) 파일을 에디터로 열어 수정한 뒤 `kubectl apply -f k8s/08-troubleshooting/01-broken-scenarios.yaml`을 다시 실행하셔도 되고, `kubectl edit`으로 직접 고치셔도 됩니다!

#### 🔍 미션 1 진단 및 해결 (`Pending` 파드 살리기)
```bash
# 1. 왜 스케줄링이 안 되었는지 Events 확인!
kubectl describe pod -n vibe-troubleshooting -l app=broken-scheduler-app
```
- `Events:` 맨 아랫줄을 보면 `0/3 nodes are available: 3 node(s) didn't match Pod's node affinity/selector`라고 나와 있습니다!
- **해결**: [`01-broken-scenarios.yaml`](./01-broken-scenarios.yaml)에서 `broken-scheduler-app`의 `nodeSelector`에 적힌 `tier: ultra-gpu-node`를 우리 클러스터에 실제로 존재하는 라벨인 **`tier: frontend`** (또는 `tier: backend`)로 고쳐주세요!

#### 🔍 미션 2 진단 및 해결 (2중 함정: `ImagePullBackOff` → `CrashLoopBackOff`)
```bash
# 1. 왜 이미지를 못 가져오는지 확인
kubectl describe pod -n vibe-troubleshooting -l app=broken-crash-app
```
- **함정 1**: 이미지가 `busybox:1.36-nonexistent-typo-tag`로 되어 있습니다. **`busybox:1.36`**으로 수정해야 합니다!
- **함정 2**: 이미지만 고치고 배포해 보면 이번에는 파드가 **`Error` / `CrashLoopBackOff`**에 빠집니다! 그때 `kubectl logs -n vibe-troubleshooting -l app=broken-crash-app`으로 로그를 보면 `sh: sleeeeep: not found`가 찍혀 있습니다!
- **해결**: `command`의 `sleeeeep 3600` 오타를 **`sleep 3600`**으로 함께 고쳐주세요!

#### 🔍 미션 3 진단 및 해결 (`Running`인데 접속이 안 되는 `Service` 고치기)
```bash
# 1. Service가 파드를 찾았는지(Endpoints) 확인 -> <none>으로 비어 있음!
kubectl get endpoints -n vibe-troubleshooting broken-web-service

# 2. 파드의 실제 라벨과 포트 확인
kubectl get pods -n vibe-troubleshooting -l app=lotto-mini-web --show-labels
```
- **함정 1 (라벨 불일치)**: `broken-web` 파드의 라벨은 `role: frontend-ui`인데, `broken-web-service`의 `selector`에는 `role: wrong-typo-label`이라고 적혀 있어서 파드를 하나도 못 찾고 있습니다! **`role: frontend-ui`**로 맞춰주세요.
- **함정 2 (포트 불일치)**: `broken-web` 컨테이너(`httpd`)는 **`8080` 포트**(`containerPort: 8080`)를 열고 있는데, `broken-web-service`의 `targetPort`는 **`9999`**로 엉뚱한 포트를 찌르고 있습니다! **`targetPort: 8080`**으로 고쳐주세요.

---

### Step 3: 수정 사항 반영 및 자동 채점 스크립트 실행!
[`01-broken-scenarios.yaml`](./01-broken-scenarios.yaml)에서 위 3가지 미션을 수정하고 저장하셨다면, 클러스터에 반영하고 채점 스크립트를 돌려보세요!

```bash
# 1. 수정한 매니페스트 다시 적용
kubectl apply -f k8s/08-troubleshooting/01-broken-scenarios.yaml

# 2. 파드들이 모두 1/1 Running이 될 때까지 5초 대기 후 상태 확인
kubectl get pods,svc,ep -n vibe-troubleshooting

# 3. 🩺 자동 채점 스크립트 실행! (3 / 3 만점이 나오는지 확인!)
bash k8s/08-troubleshooting/02-verify-fixes.sh
```

### Step 4: 모의고사 완료 후 시험장 네임스페이스 깔끔하게 정리(Cleanup)
3점 만점을 확인하셨다면, 다음 **Phase 2 (Helm)** 실습을 위해 임시 시험장 네임스페이스(`vibe-troubleshooting`)만 깔끔하게 지워줍니다:
```bash
kubectl delete namespace vibe-troubleshooting
```
(우리의 본진인 `vibe-lotto` 네임스페이스는 아무 영향 없이 그대로 안전하게 유지됩니다!)
