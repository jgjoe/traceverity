# V3 Linux 서비스 배포와 장애 복구

## 1. 목적과 검증 범위

로컬 Multipass VM 한 대에서 BPIC12를 배포하고 장애 복구 후에도 같은 API 결과가 나오는지 확인했다.
Ubuntu 24.04.5 LTS, 커널 `6.8.0-155-generic`, uv 0.14.0, Nginx 1.24.0, ShellCheck 0.9.0을 사용했다.
기준 revision은 `0f0359d`이며 6절의 수정도 VM에 반영했다.
[실측 요약](../evidence/v3-linux-ops-summary.json)에 명령 출력 발췌와 복구별 대조 결과를 담았다.

- 앱은 인증 없이 localhost에서 쓰는 구조다. Nginx를 통하면 업로드와 빌드도 가능하므로
  신뢰할 수 있는 관리 대역에만 열었다. 자체 서명 TLS는 사용자 인증을 제공하지 않는다.
- `MemoryMax=1G`는 이 VM의 서비스 한도다. [기존 합성 200만 이벤트 실험](../evidence/performance/README.md#import-peak-rss)에서
  개선 후 프로세스 피크 RSS 중앙값은 732.4 MiB, 최댓값은 748.3 MiB였다.
  이번 cgroup `MemoryPeak`와 측정 대상이 다르며 동시 적재 시 여유 메모리를 보장하지 않는다.
- AWS EC2, Let's Encrypt, S3는 미검증이다. 상용 서비스의 가용성이나 보안 수준은 평가하지 않았다.

## 2. 배포와 접근 범위

호스트에서 `web`의 `npm run build` 결과를 준비한다. 전용 VM에 `.env.example`, `pyproject.toml`,
`uv.lock`, `src/piw`, `deploy`, `scripts/ops`, `web/dist`를 상대 경로 그대로 전송한다.
아래 예의 작업 디렉터리는 `/tmp/traceverity-stage`다. 그 아래에 BPIC12 압축 파일도 둔다.
root의 PATH에 `/usr/local/bin/uv`가 필요하다. `<MGMT_CIDR>`에는 현재 SSH 클라이언트를
포함하는 신뢰 대역을 넣는다. SSH에서는 연결 정보를 보존한다.

```bash
cd /tmp/traceverity-stage
sudo --preserve-env=SSH_CONNECTION bash deploy/install.sh \
  --allow-cidr '<MGMT_CIDR>' --bpic12 "$PWD/BPI_Challenge_2012.xes.gz" \
  --web-dist-src "$PWD/web/dist"
```

실측은 Multipass에서 호스트 주소와 SSH 22번을 확인한 뒤 `sudo bash deploy/install.sh --local-console`에
같은 세 인수를 붙여 실행했다. 일반 SSH 접속에서 `--local-console`로 연결 검사를 건너뛰지 않는다.
설치기는 UFW 기본 수신 정책과 Nginx 기본 사이트를 변경한다. 기존 방화벽 규칙이 없는 전용 VM을 사용했다.
원본 SHA-256 검사와 초기 DB 빌드가 통과했고 재실행 시 `Existing canonical database retained`,
`Skipping adding existing rule`을 확인했다. 두 실행 모두 exit 0이었다.

`ps -eo user,group,pid,cmd`와 `systemctl show traceverity`로 전용 계정 `traceverity`를 확인했다.
`ss -tulpn`에서 `piw-web`은 `127.0.0.1:8000`, Nginx는 `0.0.0.0:80`과 `0.0.0.0:443`을 열었다.
Nginx가 React 정적 파일을 제공하고 `/api`를 내부 포트로 전달한다.

| `stat -c '%a %U:%G %n'` 대상 | 소유자:그룹 | 모드 |
|---|---|---|
| `/opt/traceverity`, `/var/lib/traceverity`, `/var/log/traceverity` | root:traceverity | 750 |
| `/var/lib/traceverity` 아래 `core`, `datasets`, `imports` | traceverity:traceverity | 750 |
| `/var/log/traceverity/ops.log` | root:traceverity | 660 |
| `/var/www/traceverity` | root:root | 755 |
| `/var/backups/traceverity` | root:root | 700 |
| `/etc/traceverity/traceverity.env`, `/etc/traceverity/tls/server.key` | root:root | 600 |
| `/etc/traceverity/tls/server.crt` | root:root | 644 |

`sudo ufw status verbose`에서 기본 수신 거부, `<MGMT_CIDR>`의 TCP 22·80·443 허용을 확인했다.
Windows 호스트에서 `<VM_IPV4>`를 VM 주소로 바꿔 측정했다. `-k`는 자체 서명 환경의 응답 확인에만 썼다.

```powershell
curl.exe -skI 'https://<VM_IPV4>/'
curl.exe -sk https://<VM_IPV4>/api/health
curl.exe -sk https://<VM_IPV4>/api/logs/bpic2012/summary
curl.exe -skI http://<VM_IPV4>/
curl.exe -v --max-time 5 http://<VM_IPV4>:8000/api/health
```

HTTPS 루트는 200과 React HTML, HTTP 루트는 301과 `Location: https://<VM_IPV4>/`를 반환했다.
8000 직접 접속은 5,009 ms 후 curl exit 28이었다. API 기준값은 5절에 있다.

## 3. 프로세스와 로그

```bash
systemctl status traceverity --no-pager
systemctl show traceverity -p MemoryMax -p CPUQuotaPerSecUSec -p ReadWritePaths
systemd-analyze security traceverity.service
sudo journalctl -u traceverity -n 30 --no-pager
sudo logrotate -d /etc/logrotate.conf
```

- `traceverity.service`는 active (running)이었다. journal에 `Uvicorn running on http://127.0.0.1:8000`이 남았다.
  `EnvironmentFile`의 값을 CLI 인수로 전달하며 `Restart=on-failure`, `CPUQuota=150%`,
  `MemoryMax=1073741824` 바이트가 적용됐다.
- `NoNewPrivileges=yes`, `ProtectSystem=strict`, `ReadWritePaths=/var/lib/traceverity /var/log/traceverity`를
  확인했다. systemd의 노출도 평가는 **6.5 MEDIUM**이었다.
- logrotate dry-run은 exit 0, 중복 항목을 포함한 오류 0건이었다. `considering log /var/log/traceverity/ops.log`를
  확인했다. 설정은 매일 회전, 14개 보관, 지연 압축이다. 실제 일일 회전은 측정하지 않았다.

## 4. 운영 자동화와 복원 검증

전송한 디렉터리에서 ShellCheck를 실행했다. 세 스크립트 모두 `set -euo pipefail`을 사용한다.
설치 후에는 systemd가 `/etc/traceverity/traceverity.env`를 읽도록 서비스 단위로 실행했다.

```bash
shellcheck deploy/install.sh scripts/ops/{healthcheck,backup_verify,resource_check}.sh
sudo systemctl start traceverity-{healthcheck,resource,backup}.service
systemctl show traceverity-{healthcheck,resource,backup}.service -p Result -p ExecMainStatus
sudo tail -n 14 /var/log/traceverity/ops.log
systemctl list-timers --all 'traceverity-*'
sudo journalctl -u 'traceverity-*.service' --no-pager
```

ShellCheck 4개 파일과 최종 수동 실행 3건 모두 exit 0이었다. 아래 시각은 2027-01-02 KST의
타이머 `LastTriggerUSec`와 서비스 journal을 대조한 값이다. `ops.log`와 백업 파일명은 UTC다.

| 작업 | 설정 | 실제 트리거 | 최종 수동 실행 |
|---|---|---|---|
| healthcheck | 1분 간격 | 05:24:35 | systemd active, 내부 HTTP와 인증서를 지정한 HTTPS 모두 ready |
| resource | 5분 간격 | 05:23:30 | 디스크 16%, inode 5%, 가용 메모리 78%, 재시작 0회 |
| backup | 매일 02:00 | 05:25:41 | 체크섬 일치, `restored ready=1` |

백업 타이머만 `/run/systemd/system/traceverity-backup.timer.d/99-observe.conf`에
`[Timer]`, `OnActiveSec=60s`, `AccuracySec=1s`를 한 줄씩 넣고 daemon-reload 후 재시작했다.
트리거 직후 임시 설정을 지우고 다시 로드·재시작해 다음 실행이 02:00임을 확인했다.

`backup_verify.sh`는 DuckDB·등록 정보·업로드·환경 파일을 복사하고 `SHA256SUMS`를 작성한다.
임시 경로에 풀어 해시를 검사하고 서비스 계정으로 `DatasetResolver`의 `log_id`, 상태, `dataset_id`를
원본과 대조한 뒤 아카이브를 확정한다. 보존 설정은 14일이다. 이번 복원 대상은 기본 DB 한 개였다.
최종 `traceverity-20270101T202902Z.tar.gz`의 SHA-256은
`b8f86a6b7c98c65aac682e3495c80dfb44635e9def313232bb153e4bcf41d38e`다.
별도 임시 경로에서 `sha256sum --check --strict SHA256SUMS`로 DB와 환경 파일 모두 `OK`를 확인했다.

## 5. 장애 4종 Runbook

**실험용 전용 VM에서만 재현한다.** 아래 VM 명령은 root Bash 기준이다. 복구용 콘솔을 확보하고
다른 업로드와 적재를 중단한다. PID, 파일명, 용량은 이번 실행 값이다. 현재 출력에서 대상을 다시 확인한다.
각 복구 직후에는 5.5의 공통 점검을 실행한다.

### 5.1. 포트 충돌과 시작 제한

서비스를 중지하고 8000에 임시 Python 리스너를 띄웠다. `Restart=on-failure`가 재기동을 반복하다
60초 안에 시작 제한 5회에 도달했다.

```bash
systemctl stop traceverity
python3 -c 'import socket,time; s=socket.socket(); s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1); s.bind(("127.0.0.1",8000)); s.listen(); time.sleep(75)' &
listener=$!
sleep 1
ss -tulpn | grep 8000
systemctl start traceverity
# 재시작 반복 후 failed 상태에서 확인
systemctl status traceverity --no-pager
systemctl show traceverity -p NRestarts -p StartLimitBurst
journalctl -xeu traceverity -n 40 --no-pager
```

```text
127.0.0.1:8000      0.0.0.0:*    users:(("python3",pid=6035,fd=3))
Active: failed (Result: exit-code)
NRestarts=5
StartLimitBurst=5
[Errno 98] error while attempting to bind on address ('127.0.0.1', 8000): address already in use
Start request repeated too quickly.
```

리스너가 잡은 주소와 bind 오류의 주소가 일치했다. 같은 셸에서 `kill "$listener"`로 임시 리스너를
종료하고 `systemctl reset-failed traceverity && systemctl start traceverity`로 시작 제한을 해제하고 기동했다.

### 5.2. 디스크 사용률과 삭제된 열린 파일

루트 디스크를 채우지 않도록 128 MiB ext4 이미지를 사용했다. 기존 로그를 복사한 뒤 원래 디렉터리
위에 마운트했다. 아래 절차는 종료 시 Nginx를 멈추고 마운트를 해제한 뒤 원본과 사본을 대조한다.
마운트 해제나 대조가 실패하면 사본을 유지하고 원인을 확인한다.

```bash
(
  set -euo pipefail
  dir=/var/log/nginx
  if mountpoint -q "$dir"; then exit 1; fi
  work=$(mktemp -d /tmp/traceverity-disk.XXXXXXXX)
  restore_logs() {
    systemctl stop nginx || return 1
    if mountpoint -q "$dir"; then umount "$dir" || return 1; fi
    if test -d "$work/original"; then diff -qr "$work/original" "$dir" || return 1; fi
    systemctl start nginx || return 1
    rm -rf -- "$work"
  }
  trap restore_logs EXIT
  truncate -s 128M "$work/logs.ext4"
  mkfs.ext4 -q -F "$work/logs.ext4"
  systemctl stop nginx
  cp -a "$dir" "$work/original"
  mount -o loop,nodev,nosuid,noexec "$work/logs.ext4" "$dir"
  mountpoint -q "$dir"
  systemctl start nginx
  curl -fsS --cacert /etc/traceverity/tls/server.crt https://127.0.0.1/api/health
  avail=$(df -B1M --output=avail "$dir" | tail -1)
  ((avail > 90 && avail < 128))
  dd if=/dev/zero bs=1M count="$((avail-3))" of="$dir/access.log" oflag=append conv=notrunc,fsync
  df -h "$dir"
  mountpoint -q "$dir"
  rm "$dir/access.log"
  df -h "$dir"
  du -sh "$dir"
  lsof +L1
  nginx -s reopen
  sleep 1
  df -h "$dir"
  lsof +L1 || true
)
```

92 MiB를 추가한 뒤 파일을 지워도 `df`는 97%였다. `du`는 20K만 집계했다.

```text
/dev/loop0      104M   93M  3.0M  97% /var/log/nginx
20K     /var/log/nginx
nginx     6216 www-data    4w   REG    7,0 96469087     0   13 /var/log/nginx/access.log (deleted)
```

Nginx master와 worker 두 개가 삭제된 파일을 열고 있었다. `nginx -s reopen`으로 USR1을 보내
로그를 다시 연 뒤 사용률은 1%, 해당 파일의 열린 핸들은 0개였다. `lsof +L1` 전체에는 실험과 무관한
기존 `/usr/bin/python3.12 (deleted)` 1건이 남았다. 원래 로그를 다시 노출하고 Nginx를 기동했다.

### 5.3. 서비스 메모리 한도 초과

`datasets`와 `imports`가 비어 있는 전용 환경에서만 실행한다. 실측은 전송한 BPIC12 파일을 썼다. 아래 명령은 같은 SHA-256의 설치본을 사용한다.
먼저 기본 한도에서 아래 함수를 한 번 실행해 정상 적재와 사용량을 확인한다.

```bash
build_probe() {
  local url=https://127.0.0.1/api/imports crt=/etc/traceverity/tls/server.crt
  local file=/var/lib/traceverity/raw/BPI_Challenge_2012.xes.gz preview id payload
  preview=$(curl -fsS --cacert "$crt" -H 'Content-Type: application/octet-stream' \
    --data-binary @"$file" "$url/preview?filename=BPI_Challenge_2012.xes.gz") || return 1
  id=$(jq -er '.import.import_id' <<< "$preview") || return 1
  payload=$(jq -cn --arg id "$id" '{import_id:$id,log_id:"bpic2012-oom-probe",display_name:"BPIC12 OOM probe"}')
  curl -sS --cacert "$crt" -w '\nhttp=%{http_code}\n' -H 'Content-Type: application/json' \
    -d "$payload" "$url/build"
}
systemctl show traceverity -p MemoryCurrent -p MemoryPeak
ps -p "$(systemctl show traceverity -p MainPID --value)" -o pid,rss,cmd
build_probe
systemctl show traceverity -p MemoryCurrent -p MemoryPeak
```

유휴 `MemoryCurrent`는 61,517,824 바이트, 프로세스 RSS는 109,400 KiB였다. 정상 빌드는 HTTP 200,
`MemoryPeak`는 150,069,248 바이트였다. 두 cgroup 측정값 사이인 80 MiB로 제한하고 swap을 막았다.

```bash
drop=/etc/systemd/system/traceverity.service.d/99-oom-test.conf
mkdir -p "$(dirname "$drop")"
( set -C; printf '[Service]\nMemoryMax=80M\nMemorySwapMax=0\n' > "$drop" ) &&
  systemctl daemon-reload && systemctl restart traceverity
# 새 프로세스가 8000에서 수신하고 한도가 적용된 뒤 동일 요청
nc -zv 127.0.0.1 8000
systemctl show traceverity -p MemoryMax -p MemorySwapMax
build_probe
dmesg -T | grep -iE 'oom|killed process|memory cgroup'
systemctl status traceverity --no-pager
free -h
journalctl -u traceverity -n 30 --no-pager
```

```text
http=502 elapsed=4.472200
Memory cgroup out of memory: Killed process 6458 (piw-web)
Active: activating (auto-restart) (Result: oom-kill)
Mem:           1.9Gi       360Mi       709Mi       888Ki       998Mi       1.5Gi
traceverity.service: Failed with result 'oom-kill'.
```

VM에는 가용 메모리가 1.5 GiB 남아 있었다. 커널이 서비스 cgroup의 한도 초과로 `piw-web`을 종료했다.
동시에 실행된 healthcheck도 `curl: (56) Recv failure: Connection reset by peer`로 exit 1이었다.

1. 서비스를 멈추고 이번에 만든 `99-oom-test.conf`만 제거한다.
2. `/var/lib/traceverity/datasets`에서 시험 DB와 `.building`, WAL, 중단된 빌드의 `piw-events-*.tsv`를
   확인한다. 이번에 생성된 파일만 정리한다. `registry.json`에 시험 ID만 있고 원래 파일이 없었던 경우에만
   해당 파일을 제거한다. `imports`에서도 preview의 `import_id`에 해당하는 업로드와 빈 임시 디렉터리를 정리한다.
3. `systemctl daemon-reload && systemctl reset-failed traceverity && systemctl restart traceverity` 후
   `MemoryMax=1073741824`, `MemorySwapMax=infinity`를 확인한다. 헬스 점검을 새로 실행해 exit 0을 확인했다.

### 5.4. 방화벽과 프록시 오류 구분

**A. 443 차단.** SSH 규칙은 유지하고 VM에서 `ufw delete allow proto tcp from <MGMT_CIDR> to any port 443`을
실행했다. `ufw status verbose`에는 22와 80만 남았다. Windows에서 확인 후 성공 여부와 무관하게
`ufw allow proto tcp from <MGMT_CIDR> to any port 443`으로 복구한다. 명령의 대역 표시는 실제 CIDR로 치환한다.

```powershell
curl.exe --noproxy '*' -vk --max-time 5 https://<VM_IPV4>/api/health
```

```text
*   Trying <VM_IPV4>:443...
curl: (28) Connection timed out after 5014 milliseconds
```

TCP 연결 단계에서 시간 초과가 발생했다. 규칙 복구 후 같은 호스트에서 HTTPS 200을 확인했다.

**B. 잘못된 upstream.** `/etc/nginx/snippets/traceverity-common.conf`를 복사해 두고
`proxy_pass`의 포트를 8000에서 사용하지 않는 8099로 바꿨다. `nginx -t && systemctl reload nginx`
후 다음 명령으로 외부 수신과 내부 연결을 구분했다.

```bash
curl -vk --cacert /etc/traceverity/tls/server.crt https://127.0.0.1/api/health
nc -zv 127.0.0.1 8099
nc -zv 127.0.0.1 8000
ufw status verbose
tail -n 20 /var/log/nginx/error.log
```

```text
< HTTP/1.1 502 Bad Gateway
nc: connect to 127.0.0.1 port 8099 (tcp) failed: Connection refused
Connection to 127.0.0.1 8000 port [tcp/*] succeeded!
connect() failed (111: Connection refused) while connecting to upstream
```

443 허용 규칙과 앱의 8000 리스너가 유지된 상태에서 Nginx가 8099로 연결했다.
저장한 설정을 복원하고 `nginx -t && systemctl reload nginx` 후 `proxy_pass`가 8000인지 확인한다.

### 5.5. 복구 후 공통 점검

```bash
systemctl start traceverity-healthcheck.service
systemctl show traceverity-healthcheck.service -p Result -p ExecMainStatus
systemctl status traceverity --no-pager
for path in health logs/bpic2012/summary; do
  curl -fsS --cacert /etc/traceverity/tls/server.crt -w '\nhttp=%{http_code}\n' \
    "https://127.0.0.1/api/$path"
done
```

두 API의 전체 JSON을 Windows에서 얻은 기준 응답과 대조했다. 모든 행에서 `status=ok`,
`canonical_dataset.status=ready`, `datasets.unavailable=0`이고 두 응답이 각각 기준과 일치했다.

| 시점 | systemd | health / summary HTTP | 케이스 | raw 이벤트 | 분석 이벤트 | variant |
|---|---|---|---:|---:|---:|---:|
| 배포 기준 | active | 200 / 200 | 13,087 | 262,200 | 164,506 | 4,336 |
| 포트 복구 | active | 200 / 200 | 13,087 | 262,200 | 164,506 | 4,336 |
| 로그 복구 | active | 200 / 200 | 13,087 | 262,200 | 164,506 | 4,336 |
| OOM 복구 | active | 200 / 200 | 13,087 | 262,200 | 164,506 | 4,336 |
| 443 복구 | active | 200 / 200 | 13,087 | 262,200 | 164,506 | 4,336 |
| upstream 복구 | active | 200 / 200 | 13,087 | 262,200 | 164,506 | 4,336 |
| 최종 정리 후 | active | 200 / 200 | 13,087 | 262,200 | 164,506 | 4,336 |

최종 `NRestarts=0`, 타이머 3개 active를 확인했다. 임시 drop-in, loopback, 전송 디렉터리,
시험 데이터셋과 업로드는 남지 않았다.

## 6. 실배포 중 수정한 항목

| 파일 | 관측 | 수정과 확인 |
|---|---|---|
| `deploy/install.sh` | ShellCheck SC2163, SC2015 | 검증한 환경변수 할당을 명시하고 포트 검사를 if로 분리했다. ShellCheck와 재설치가 통과했다. |
| `deploy/nginx/traceverity-selfsigned.conf` | HTTP 루트 HEAD가 308을 반환했다. | GET·HEAD만 301로 바꾸고 다른 메서드는 308을 유지했다. 호스트에서 HEAD 301과 HTTPS 목적지를 확인했다. |
| `scripts/ops/backup_verify.sh` | `find: missing argument to -exec`로 백업이 종료됐다. | `cp -t`로 목적지를 앞에 두어 `{} +`를 붙였다. 수동 실행과 타이머 모두 복원 검증까지 통과했다. |

## 7. AWS EC2 이관 시 확인할 사항 (미검증)

**인증과 IP 제한을 모두 적용하기 전에는 외부에 공개하지 않는다.** 아래는 이관 절차이며 이번 실측 범위 밖이다.

1. 전용 인스턴스의 보안 그룹과 UFW에서 SSH·웹 접근 대역을 제한한다. 8000은 loopback에 유지한다.
   관리 접속 경로와 인증서 발급·갱신 방식을 먼저 정한다.
2. `deploy/nginx/traceverity-letsencrypt.conf.template`의 `__DOMAIN__`을 치환하고 인증서와
   `/etc/nginx/traceverity.htpasswd`를 별도로 준비한다. UI와 API 양쪽에 Basic Auth를 적용한다.
   설치기가 자체 서명 사이트를 설정하므로 재설치 때도 활성 사이트와 인증 범위를 다시 확인한다.
3. 기존 헬스 점검은 자체 서명 인증서와 loopback 주소를 사용한다. 도메인·신뢰 체인·인증에 맞게
   변경하고 `nginx -t`, 접근 차단, 인증 후 정상 응답, 타이머 실행을 다시 검증한다.
4. `BACKUP_S3_URI`는 기본값이 비어 있다. 환경 파일과 업로드가 백업에 포함되므로 저장 대상의 접근 권한과
   암호화를 확인한다. AWS CLI와 최소 권한 인스턴스 역할을 준비하고 업로드 및 원격 복원 검증을 별도로 수행한다.
