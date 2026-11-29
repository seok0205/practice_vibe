# Module 7: CKA 전용 클러스터 운영 (노드 유지보수 `drain`, `etcd` 백업/복구, `kubeadm` 업그레이드)

> **학습 목표**: CKA 시험의 **클러스터 아키텍처 및 운영(25% 비중)** 영역에서 매 시험마다 빠지지 않고 출제되는 3대 필수 과제(**① `kubectl drain / uncordon` 노드 유지보수**, **② `etcdctl snapshot save / restore` 백업 및 복구**, **③ `kubeadm` 클러스터 무중단 버전 업그레이드 절차**)를 마스터합니다.

---

## 1. 앞선 Module 0 ~ 6와의 충돌 방지 설계 (Zero-Disruption Analysis)

현재 우리의 `vibe-cluster`에는 Module 1 ~ 6에서 구축한 리소스들이 살아 움직이고 있습니다. 이번 Module 7 실습에서 노드를 비우거나(`drain`) `etcd`를 백업할 때 기존 클러스터가 망가지지 않도록 아래 3가지를 정밀하게 분석하여 설계했습니다:

1. **왜 `vibe-cluster-worker2`가 아니라 `vibe-cluster-worker` (1번 워커)를 `drain` 대상으로 선택했나요?**
   - `vibe-cluster-worker2`(`tier=backend`)에는 단일 레플리카인 `mysql` 파드와 Module 5의 `backup-inspector`, `rbac-security-auditor` 같은 단독 Pod(Deployment가 아닌 순수 `kind: Pod`)가 떠 있습니다.
   - 반면 **`vibe-cluster-worker` (`tier=frontend`)**에는 `vibe-lotto-app` 레플리카 1개와 `DaemonSet`(`node-health-agent`, `kindnet`, `kube-proxy`)만 떠 있으므로, 이 노드를 `drain`하면 **MySQL 연결이나 단독 파드를 전혀 건드리지 않고 `vibe-lotto-app` 파드가 `worker2` 노드로 무중단 이사(Eviction)하는 과정을 100% 안전하게 관찰**할 수 있습니다!
2. **`PodDisruptionBudget` (`minAvailable: 1`) 연동**:
   - `vibe-lotto-app`은 `replicas: 2`이므로 `minAvailable: 1`로 설정하여 `drain` 시 1개는 항상 살아있도록 보장하면서 데드락 없이 즉시 퇴거가 진행되도록 설계했습니다.
3. **`etcd` 스냅샷 저장 경로 (`/var/lib/etcd/vibe-snapshot.db`)**:
   - Control Plane 노드의 `/var/lib/etcd` 디렉토리는 호스트(마스터 노드 컨테이너)와 `etcd` Static Pod가 `hostPath`로 공유하는 볼륨입니다. 따라서 이곳에 스냅샷을 저장하면 `etcd` 파드 안에서도, 마스터 노드 호스트에서도 파일이 즉시 보이며 기존 데이터베이스 운영에 전혀 영향을 주지 않습니다.

---

## 2. 핵심 개념 1: 노드 유지보수 3단계 (`cordon` → `drain` → `uncordon`)

워커 노드의 OS 커널을 패치하거나 하드웨어를 점검할 때 그냥 서버 전원을 끄면 그 위의 파드들이 죽어버립니다. 반드시 아래 3단계를 거쳐야 합니다:

```mermaid
flowchart LR
    Step1["1. kubectl cordon <노드>\n(SchedulingDisabled)\n새로운 파드 배정만 차단\n기존 파드는 계속 실행됨"] --> Step2["2. kubectl drain <노드>\n--ignore-daemonsets\n기존 파드들을 다른 노드로\n안전하게 이사(Evict)시킴!"]
    Step2 --> Maint["🛠️ 노드 유지보수 작업\n(OS 패치 / kubelet 업그레이드)"]
    Maint --> Step3["3. kubectl uncordon <노드>\n(Ready 복귀)\n다시 새 파드가 스케줄링되도록\n잠금 해제!"]
```

| 명령어 | 노드 상태 (`STATUS`) 변화 | 기존 실행 중인 파드 | 새로 생성되는 파드 |
| :--- | :--- | :--- | :--- |
| **`kubectl cordon <node>`** | `Ready,SchedulingDisabled` | **그대로 유지됨** | 이 노드에 배치 안 됨 |
| **`kubectl drain <node> --ignore-daemonsets`** | `Ready,SchedulingDisabled` | **다른 노드로 즉시 이사(퇴거)됨!** | 이 노드에 배치 안 됨 |
| **`kubectl uncordon <node>`** | `Ready` | 그대로 유지됨 | **다시 정상 배치됨!** |

> **🔥 CKA 시험 100% 주의점**:
> `kubectl drain <노드명>`을 그냥 치면 클러스터의 모든 노드에 떠 있는 `DaemonSet`(`kube-proxy`, `calico/kindnet`, 우리의 `node-health-agent`) 때문에 에러가 나며 거부됩니다!
> 따라서 시험장에서는 무조건 **`kubectl drain <노드명> --ignore-daemonsets --delete-emptydir-data`** 옵션을 세트로 붙여야 합니다!

---

## 3. 핵심 개념 2: `etcd` 백업 및 복구 (`etcdctl snapshot save / restore`)

Kubernetes의 모든 상태(Pod, Service, ConfigMap, Secret)는 오직 **`etcd`**에만 저장됩니다.
CKA 시험에서는 **"현재 실행 중인 `etcd`의 스냅샷을 `/srv/data/etcd-snapshot.db`에 저장하라"**는 문제가 매 시험마다 출제됩니다.

### 3.1 왜 인증서 옵션 3개(`--cacert`, `--cert`, `--key`)를 넣어야 하나요?
`etcd`는 상호 TLS(mTLS)로 보호되어 있어서 인증서 없이는 접속을 거부합니다.
시험장에서 인증서 파일 경로를 외울 필요 없이 **`/etc/kubernetes/manifests/etcd.yaml`** 파일을 열어서 3개의 플래그를 컨닝하면 됩니다:

| `etcd.yaml`에 적힌 서버 설정 이름 | `etcdctl` 명령어에 넣을 옵션 이름 | 실제 경로 (kubeadm 표준) |
| :--- | :--- | :--- |
| `--trusted-ca-file` | **`--cacert`** | `/etc/kubernetes/pki/etcd/ca.crt` |
| `--cert-file` | **`--cert`** | `/etc/kubernetes/pki/etcd/server.crt` |
| `--key-file` | **`--key`** | `/etc/kubernetes/pki/etcd/server.key` |

---

## 4. 핵심 개념 3: `kubeadm` 클러스터 무중단 업그레이드 공식 순서 (CKA 25% 영역 핵심)

CKA 시험에서 **"클러스터 버전을 `1.31.0`에서 `1.31.1`로 업그레이드하라"**는 문제가 나오면 반드시 아래 순서를 지켜야 합니다 (컨트롤 플레인을 먼저 올리고 → 워커 노드를 올립니다):

```mermaid
flowchart TB
    subgraph Master["Phase A: Control Plane (마스터 노드) 업그레이드"]
        M1["1. 마스터 노드 비우기\nkubectl drain control-plane --ignore-daemonsets"]
        M2["2. kubeadm 패키지부터 업그레이드\napt-get update && apt-get install -y --allow-change-held-packages kubeadm=1.31.1-*"]
        M3["3. 업그레이드 계획 확인 및 적용 (Control Plane에만 실행!)\nkubeadm upgrade plan\nkubeadm upgrade apply v1.31.1"]
        M4["4. kubelet & kubectl 업그레이드 후 데몬 재시작\napt-get install -y --allow-change-held-packages kubelet=1.31.1-* kubectl=1.31.1-*\nsystemctl daemon-reload && systemctl restart kubelet"]
        M5["5. 마스터 노드 스케줄링 복구\nkubectl uncordon control-plane"]
        M1 --> M2 --> M3 --> M4 --> M5
    end

    subgraph Worker["Phase B: Worker Node (워커 노드) 업그레이드"]
        W1["1. 워커 노드 비우기 (마스터에서 실행)\nkubectl drain worker1 --ignore-daemonsets"]
        W2["2. 워커 노드에 SSH 접속 후 kubeadm 업그레이드\nssh worker1\napt-get install -y --allow-change-held-packages kubeadm=1.31.1-*"]
        W3["3. 워커 노드 설정 업그레이드 (주의: apply가 아니라 node!)\nkubeadm upgrade node"]
        W4["4. kubelet 업그레이드 및 재시작\napt-get install -y --allow-change-held-packages kubelet=1.31.1-*\nsystemctl daemon-reload && systemctl restart kubelet"]
        W5["5. 워커 노드 스케줄링 복구\nkubectl uncordon worker1"]
        W1 --> W2 --> W3 --> W4 --> W5
    end

    Master --> Worker
```
> **CKA 시험 채점 포인트**:
> - 마스터 노드에서는 **`kubeadm upgrade apply v1.x.y`**를 실행하지만,
> - 워커 노드에서는 버전 번호 없이 **`kubeadm upgrade node`**를 실행한다는 차이점을 꼭 기억하세요!

---

## 5. 단계별 실습 가이드 (Step-by-Step Hands-On)

이제 우리의 `vibe-cluster`에서 직접 **PDB 적용 → 워커 노드 무중단 `drain` & `uncordon` → `etcd` 스냅샷 백업 및 검증**을 차례대로 실행해 봅시다!

### Step 1: `PodDisruptionBudget` (PDB) 배포 및 확인
```bash
# 1. 최소 1개의 vibe-lotto-app 파드가 항상 살아있도록 보장하는 PDB 배포
kubectl apply -f k8s/07-cluster-ops/02-pod-disruption-budget.yaml

# 2. PDB 상태 확인 (MIN AVAILABLE: 1, ALLOWED DISRUPTIONS: 1 인지 확인!)
#    -> 현재 파드가 2개 떠 있으므로 동시에 최대 1개(ALLOWED DISRUPTIONS: 1)까지만 안전하게 내릴 수 있다는 뜻입니다!
kubectl get pdb -n vibe-lotto
```

### Step 2: `vibe-cluster-worker` 노드 유지보수 (`drain` & `uncordon`) 실습
먼저 현재 `vibe-lotto-app` 파드 2개가 어느 노드에 떠 있는지 확인한 뒤, 1번 워커 노드(`vibe-cluster-worker`)를 비워봅시다!

```bash
# 1. 드레인 전: 파드 2개가 worker와 worker2에 1개씩 나뉘어 있는지 확인
kubectl get pods -n vibe-lotto -l app.kubernetes.io/name=vibe-lotto-app -o wide

# 2. vibe-cluster-worker 노드를 유지보수 모드로 전환하며 파드 퇴거(Drain)!
#    (--force: Deployment에 속하지 않는 단독 파드인 rbac-security-auditor 등이 노드에 있어도 드레인을 진행하도록 허용!)
kubectl drain vibe-cluster-worker --ignore-daemonsets --delete-emptydir-data --force

# 3. 노드 상태 확인 -> vibe-cluster-worker가 'Ready,SchedulingDisabled'로 변한 것을 확인!
kubectl get nodes

# 4. 파드 위치 다시 확인! -> worker에 있던 파드가 종료되고 worker2 노드로 즉시 이사(2개 모두 worker2에 배치)된 것을 확인!
kubectl get pods -n vibe-lotto -l app.kubernetes.io/name=vibe-lotto-app -o wide

# 5. 노드가 1대 빠져 있는 이 순간에도 웹 서비스(http://localhost)가 1초의 끊김도 없이 200 OK를 주는지 확인!
curl -i -H "Host: lotto.vibe.local" http://localhost/api/v1/system/info
```

확인하셨다면 이제 유지보수가 끝났다고 가정하고 `vibe-cluster-worker` 노드를 다시 클러스터에 복귀(`uncordon`)시킵니다:

```bash
# 6. vibe-cluster-worker 노드의 SchedulingDisabled 잠금 해제 (Uncordon)!
kubectl uncordon vibe-cluster-worker

# 7. 노드 상태가 다시 'Ready'로 돌아왔는지 확인
kubectl get nodes
```
> **💡 CKA 상식 퀴즈**: `kubectl uncordon vibe-cluster-worker`를 치면, 아까 `worker2`로 피신 갔던 파드가 **자동으로 다시 `worker` 노드로 돌아올까요?**
> 👉 **정답: 자동으로 돌아오지 않습니다!** Kubernetes 스케줄러는 이미 잘 돌고 있는 파드를 굳이 죽여서 다시 옮기지 않습니다. 새로 생성되는 파드부터 `worker` 노드에 배정되며, 만약 지금 당장 다시 1:1로 균등 분산시키고 싶다면 `kubectl rollout restart -n vibe-lotto deploy/vibe-lotto-app`을 한 번 쳐주시면 `podAntiAffinity`에 의해 다시 양쪽 노드에 1개씩 예쁘게 나뉩니다!

```bash
# 8. 다시 양쪽 워커 노드에 1:1로 균등하게 분산 복원하기
kubectl rollout restart -n vibe-lotto deploy/vibe-lotto-app
kubectl rollout status -n vibe-lotto deploy/vibe-lotto-app
kubectl get pods -n vibe-lotto -l app.kubernetes.io/name=vibe-lotto-app -o wide
```

---

### Step 3: `etcd` 스냅샷 백업 및 검증 실습 (CKA 100% 출제!)
직접 명령어를 한 줄씩 쳐보거나, 제가 준비한 [`01-etcd-backup-verify.sh`](./01-etcd-backup-verify.sh) 스크립트를 실행해 보세요!

```bash
# 1. 마스터 노드의 etcd.yaml에서 인증서 파일 경로 3개(--trusted-ca-file, --cert-file, --key-file) 눈으로 확인하기
docker exec vibe-cluster-control-plane grep -E "cert-file|key-file|trusted-ca-file" /etc/kubernetes/manifests/etcd.yaml

# 2. etcdctl snapshot save 명령어로 클러스터 전체 상태를 '/var/lib/etcd/vibe-snapshot.db'에 백업!
kubectl exec -n kube-system etcd-vibe-cluster-control-plane -- \
  etcdctl --endpoints=https://127.0.0.1:2379 \
  --cacert=/etc/kubernetes/pki/etcd/ca.crt \
  --cert=/etc/kubernetes/pki/etcd/server.crt \
  --key=/etc/kubernetes/pki/etcd/server.key \
  snapshot save /var/lib/etcd/vibe-snapshot.db

# 3. 백업된 스냅샷 파일의 상태(HASH, REVISION, TOTAL KEYS, TOTAL SIZE)를 표 형태로 검증!
#    [최신 CKA 필수 변경점!] etcd 3.6 / 3.7+ 버전부터는 로컬 스냅샷 파일 검증(status) 및 복구(restore) 명령어가
#    'etcdctl'(네트워크 클라이언트)에서 'etcdutl'(오프라인 파일 유틸리티, c가 빠진 utl!)로 완전히 분리되었습니다!
kubectl exec -n kube-system etcd-vibe-cluster-control-plane -- \
  etcdutl snapshot status /var/lib/etcd/vibe-snapshot.db -w table
```
> `Snapshot saved at /var/lib/etcd/vibe-snapshot.db` 메시지와 함께 `HASH`, `REVISION`, `TOTAL KEYS` 테이블이 출력되면 CKA 시험에서 가장 배점이 높은 `etcd` 백업 문제를 완벽하게 정복하신 것입니다!
