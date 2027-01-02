# V3 AWS 2단계 배포와 원격 복원

## 1. 범위

[Linux 운영 실험](V3-LINUX-OPS.md)을 EC2 한 대로 확장했다. 관리 IP에서만 접속해
UI와 API의 인증 경계, BPIC12 수치, S3 백업과 복원을 확인했다.
[실측 요약](../evidence/v3-aws-stage2-summary.json)의 기준 revision은 `26ac02f`이고 시각은 UTC다.
단기 검증 후 리소스를 삭제하는 환경이다. 도메인과 Let's Encrypt는 적용하지 않았고
상시 공개 서비스의 보안이나 가용성은 평가하지 않았다.

- 사전 구성은 `ap-southeast-2`의 `t3.small`(2 vCPU, 2 GiB RAM, 15 GiB gp3), IMDSv2 필수,
  Security Group 수신 TCP 22·80·443의 관리 IPv4 한 개(/32) 허용이다.
  S3는 Block Public Access 전체 활성화와 기본 SSE-S3를 전제로 했다.
  AWS 콘솔 설정 전체를 독립적으로 감사하지 않았다.
- 대상은 Ubuntu 24.04.5 LTS였다. UFW 기본 수신 거부와 관리 IP의 TCP 22·80·443 허용,
  앱의 `127.0.0.1:8000` 바인딩을 확인했다. 외부 timeout만으로 어느 계층이 패킷을
  차단했는지는 구분할 수 없다.

## 2. 설치와 재실행

Windows 호스트의 `web/`에서 `npm run build`를 실행한다. 기존 SSH 호스트 키를 검증하고
전용 EC2의 `/tmp/traceverity-stage`(0700)에 아래 항목만 상대 경로 그대로 전송한다.

- `.env.example`, `pyproject.toml`, `uv.lock`, `src/piw/`
- `deploy/`, `scripts/ops/`, `web/dist/`, `data/raw/BPI_Challenge_2012.xes.gz`

EC2에 uv를 `/usr/local/bin/uv`로 설치한다. x86_64용
[AWS CLI v2 공식 설치기](https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip)를
임시 디렉터리에서 `unzip`으로 풀어 `sudo ./aws/install`을 실행한다.
`/usr/local/bin/aws`를 사용했다. `apache2-utils`, `shellcheck`도 준비한다.

먼저 `/etc/nginx`(0755)를 만든다. 검증 프로세스가 무작위로 만든 계정명과 비밀번호를
SSH stdin으로 넘겼다. `htpasswd -Bci`에는 고정 대체 이름을 쓰고 비밀번호를 stdin으로
전달했다. stdout에서 받은 bcrypt 해시에 실제 계정명을 결합해
`/etc/nginx/traceverity.htpasswd`에만 저장했다(`root:www-data 0640`).
인증 정보를 명령행, 셸 기록, 임시 파일에 넣지 않는다.
설치기는 인증을 요청했거나 기존 인증 스니펫이 있으면 apt-get과 UFW 변경 전에
비어 있지 않은 일반 파일인지 검사하고 심볼릭 링크를 거부한다.
파일이 없는 상태에서 설치가 중단되는 것도 확인했다.

```bash
cd /tmp/traceverity-stage
shellcheck deploy/install.sh scripts/ops/*.sh
args=(--allow-cidr '<MGMT_CIDR>' --bpic12 "$PWD/data/raw/BPI_Challenge_2012.xes.gz"
      --web-dist-src "$PWD/web/dist")
sudo --preserve-env=SSH_CONNECTION bash deploy/install.sh --basic-auth "${args[@]}"
# 3절의 인증 전후 응답을 측정한 다음 재실행한다.
sudo --preserve-env=SSH_CONNECTION bash deploy/install.sh "${args[@]}"
```

두 번 모두 exit 0이었다. 재설치 시 `Existing canonical database retained`와
`Skipping adding existing rule`을 확인했다. 인증 스니펫은 계속 적용됐다.
의도적으로 해제할 때만 관리망 제한을 확인하고
`/etc/nginx/snippets/traceverity-auth-basic.conf`를 삭제한 뒤
`sudo nginx -t && sudo systemctl reload nginx`를 실행한다.
해제하면 관리망에서 업로드와 빌드도 인증 없이 가능하다.

## 3. Windows에서 본 접속 경계

SSH로 `/etc/traceverity/tls/server.crt`만 저장소 밖의 임시 디렉터리에 복사했다.
인증서의 `localhost` SAN을 검증하면서 실제 접속은 EC2로 보냈다.
무인증 요청과 인증 요청 모두 아래 TLS 옵션을 사용했다.

```powershell
curl.exe -q --noproxy '*' --cacert '<TEMP_CERT>' --resolve 'localhost:443:<EC2_PUBLIC_IPV4>' https://localhost/api/health
curl.exe -q --noproxy '*' -I 'http://<EC2_PUBLIC_IPV4>/'
curl.exe -q --noproxy '*' --max-time 5 'http://<EC2_PUBLIC_IPV4>:8000/api/health'
```

인증할 때만 메모리에서 만든 curl 설정을 `--config -`의 stdin으로 보낸다.
인증서 검증을 끄거나 HTTP로 자격 증명을 보내지 않는다. 각 실행 직후 임시 인증서를 삭제했다.

| 요청 | Windows에서 확인한 응답 |
|---|---|
| HTTP `/` | 301, `Location: https://<EC2_PUBLIC_IPV4>/` |
| HTTPS 무인증 `/`, `/api/health` | 각각 401. 무옵션 재설치 후에도 각각 401 |
| HTTPS 인증 `/` | 200, TraceVerity HTML |
| HTTPS 인증 `/api/health` | 200, `status=ok`, canonical `ready`, unavailable 0 |
| HTTPS 인증 `/api/logs/bpic2012/summary` | 200, 사례 13,087 · 원본 이벤트 262,200 · 분석 이벤트 164,506 · 변형 4,336 |
| HTTP 8000 직접 접속 | 5,015 ms 후 curl exit 28 |

443 서버의 `satisfy any`는 IPv4 loopback에서 인증을 생략한다.
같은 인스턴스의 다른 프로세스도 이 경로를 쓸 수 있다. 외부 요청은 Basic Auth를 통과해야 한다.
Nginx는 API에 `Authorization`을 전달하지 않고, 인증을 켜면 기존
[관측용 접근 로그 형식](../deploy/observability/nginx/traceverity-obs-format.conf)을 사용해 계정명을 제외한다.
기존 `healthcheck.sh`로 로컬 HTTP와 인증서를 지정한 HTTPS 모두 ready를 확인했다.
이 EC2에서 [관측 스택](V3-OBSERVABILITY.md)이나 장애 주입을 다시 실행하지는 않았다.

## 4. 서비스와 자동화

```bash
systemctl show traceverity -p IPAddressDeny -p NRestarts
systemd-analyze security traceverity.service
sudo logrotate -d /etc/logrotate.conf
systemctl show traceverity-{healthcheck,resource,backup}.timer -p LastTriggerUSec
systemctl show traceverity-{healthcheck,resource,backup}.service -p Result -p ExecMainStatus
```

앱과 Nginx가 active였고 재시작은 0회였다. 앱의 `IPAddressDeny=169.254.169.254/32`를
확인했다. 대상은 앱 서비스의 IPv4 IMDS 경로다. 서비스 내부에서 직접 패킷 차단을 측정하지는 않았다.
root로 실행되는 별도 백업 서비스는 인스턴스 역할을 사용했다.
노출도는 6.5 MEDIUM, logrotate dry-run 오류는 0건이었다. ShellCheck 4개 파일과
운영 스크립트 3종 수동 실행이 모두 exit 0이었다.

| 타이머 | 2027-01-02 실제 트리거(UTC) | 서비스 종료 코드 |
|---|---|---|
| healthcheck | 14:58:03 | 0 |
| resource | 14:56:59 | 0 |
| backup | 14:58:35 | 0 |

백업 관측에는 `/run/systemd/system/traceverity-backup.timer.d/99-observe.conf`의
`[Timer]`에 `OnActiveSec=30s`, `AccuracySec=1s`를 추가했다.
실행 후 파일을 삭제하고 daemon-reload와 타이머 재시작을 거쳐 다음 예약이 02:00 UTC임을 확인했다.
타이머 실행은 로컬 백업으로 측정했고 S3 경로는 다음 단계에서 설정했다.

## 5. IAM Role과 S3 복원

SSH 로그인 환경, root·로그인 사용자의 AWS 키 변수, systemd 환경과 서비스 환경 파일,
root·로그인 사용자·앱 홈의 `.aws/credentials`와 `.aws/config`에서 고정 키 설정을 찾지 못했다.
토큰 없는 메타데이터 요청은 401이었다. `aws configure list`의 키 출처는
`iam-role`이었고 `aws sts get-caller-identity`의 assumed role이 지정된 역할과 일치했다.

`/etc/traceverity/traceverity.env`(`root:root 0600`)에
`BACKUP_S3_URI=s3://<S3_BUCKET>/traceverity/backups`를 설정했다.
백업에는 환경 파일과 업로드도 포함되므로 고정 키나 인증 정보를 이 파일에 두지 않는다.

```bash
sudo bash -c 'set -a; source /etc/traceverity/traceverity.env; set +a; /usr/local/lib/traceverity/ops/backup_verify.sh'
sudo systemctl start traceverity-backup.service
aws s3api head-object --bucket '<S3_BUCKET>' --key 'traceverity/backups/<ARCHIVE>' --query ServerSideEncryption
```

수동·서비스 실행이 각각 만든 객체에서 `AES256`을 확인했다.
서비스가 올린 아카이브를 별도 임시 디렉터리로 내려받아 다음 순서로 검증했다.

1. `aws s3 cp`로 받은 파일을 `/var/backups/traceverity`의 원본과 `cmp`로 대조했다.
   동일한 파일을 `tar --no-same-owner`로 풀고 `sha256sum --check --strict SHA256SUMS`를 실행했다.
   `data/canonical.duckdb`와 `traceverity.env` 모두 OK였다.
2. 복원 디렉터리는 그룹에 탐색만 허용하고 `data/` 하위에만 읽기 권한을 줬다.
   `runuser -u traceverity -- /opt/traceverity/.venv/bin/python -I`로
   [백업 스크립트](../scripts/ops/backup_verify.sh)와 같은 방식으로 `DatasetResolver`를 실행했다.
   복원 DB 경로가 임시 디렉터리 안에 있는지 확인하고 운영 DB와 `log_id`, `status`,
   `dataset_id`를 대조했다. 결과는 `restored ready=1`이었다. 운영 DB는 교체하지 않았다.
3. `aws s3 ls`와 `s3://<S3_BUCKET>/other/denied-test.txt` 업로드는 모두 `AccessDenied`였다.
   두 거부 사례로 전체 IAM 정책의 최소 권한을 증명할 수는 없다.

이번 역할에는 복원·정리 권한도 있었다. 장기 운영에서는 EC2 역할을 백업 경로의
`s3:PutObject`와 필요 시 `s3:AbortMultipartUpload`로 제한한다. 복원·검증용
`s3:GetObject`와 정리용 `s3:DeleteObject`는 별도 관리자 자격 증명으로 분리한다.
[작업별 S3 권한](https://docs.aws.amazon.com/AmazonS3/latest/userguide/using-with-s3-policy-actions.html)을 기준으로 부여한다.

## 6. 정리와 회귀

예약 재업로드를 막으려고 `BACKUP_S3_URI`를 원래 빈 값으로 되돌렸다.
검증 객체 두 건만 삭제한 뒤 각각 HEAD 404와 `traceverity/` 아래 0건을 확인했다.
버킷 루트 목록은 `AccessDenied`였다. 임시 복원 디렉터리와 EC2 스테이징도 삭제했다.

호스트의 `PIW_REQUIRE_REAL_DATA=1 uv run pytest -q`는 235건 통과, 경고 2건이었다.
`web/`의 `npm run build`와 `npm run test:e2e`(Chromium 2건)도 통과했다.

EC2와 로컬 백업, S3 버킷, IAM 역할과 Security Group은 남아 있다.
승인 후 콘솔에서 인스턴스를 종료하고 잔여 볼륨을 확인한다. 버킷 전체와 버전·삭제 마커를
확인한 뒤 버킷을 삭제한다. 인스턴스 프로필과 역할의 연결을 해제하고 전용 프로필·역할·정책,
사용이 끝난 전용 Security Group을 정리한다.
