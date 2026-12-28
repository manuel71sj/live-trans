#!/bin/bash
# 무료 Apple 계정 서명은 7일 뒤 만료된다. 마지막 설치본 만료가 4일 안쪽으로 다가오면
# 새 프로파일로 다시 빌드해 iPhone에 덮어 설치한다(설정과 API 키는 유지된다).
# launchd(scripts/kr.manuel71.livetrans.refresh.plist)가 평일에 매시간 실행한다.
# Mac이 잠겨 있거나 화면이 꺼진 채 깨어난 상태면 다음 시간으로 미루고, 실패하면 하루 한 번 알린다.
#   LIVETRANS_DEVICE  설치할 iPhone UDID (xcrun devicectl list devices)
set -euo pipefail

: "${LIVETRANS_DEVICE:?LIVETRANS_DEVICE(iPhone UDID)를 지정하세요}"

REPO="$(cd "$(dirname "$0")/.." && pwd)"
STATE_DIR="$HOME/Library/Logs/LiveTrans"
STAMP="$STATE_DIR/installed-expiry"
NOTIFIED="$STATE_DIR/failure-notified"
PROFILES="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"
APP="$REPO/build/ios/Build/Products/Debug-iphoneos/LiveTrans.app"
BUNDLE_ID="kr.manuel71.LiveTrans"
RENEW_BEFORE=$((4 * 24 * 3600))

# launchd는 셸 프로필을 읽지 않으므로 빌드 도구(xcodegen) 경로를 직접 잡는다.
export PATH="/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"

mkdir -p "$STATE_DIR"
log() { echo "[$(date '+%F %T')] $*"; }

# 프로파일 파일의 만료 시각(epoch 초)
profile_expiry() {
  local d
  d=$(security cms -D -i "$1" | plutil -extract ExpirationDate raw -o - -)
  date -j -u -f "%Y-%m-%dT%H:%M:%SZ" "$d" +%s
}

# 실패로 끝나면 단계·원인·현재 만료 시각을 하루 한 번만 알린다.
STAGE="준비"
on_exit() {
  local code=$? today reason expiry="기록 없음"
  (( code != 0 )) || return 0
  # 이번 실행의 로그에서 첫 오류 문구를 뽑는다. 설치 거부는 구체적인 사유 줄을 쓴다.
  reason=$(awk '/^\[20/ { r = "" }
    r == "" && sub(/.*(error: |ERROR: )/, "") { r = $0 }
    sub(/.*NSLocalizedRecoverySuggestion = /, "") { r = $0 }
    END { print substr(r, 1, 120) }' "$STATE_DIR/refresh.log")
  log "실패: $STAGE (종료 코드 $code)"
  today=$(date +%F)
  if [[ -f "$NOTIFIED" && "$(cat "$NOTIFIED")" == "$today" ]]; then return 0; fi
  if [[ -f "$STAMP" ]]; then expiry=$(date -r "$(cat "$STAMP")" '+%m/%d %H:%M'); fi
  osascript -e 'on run argv' -e 'display notification (item 2 of argv) with title (item 1 of argv)' -e 'end run' \
    "LiveTrans 갱신 실패: $STAGE" "만료 $expiry. ${reason:-원인은 refresh.log 확인}"
  echo "$today" > "$NOTIFIED"
}
trap on_exit EXIT

# 잠든 동안 밀린 실행이 주말에 돌 수 있어 요일을 다시 확인한다.
if (( $(date +%u) > 5 )); then
  log "건너뜀: 주말"
  exit 0
fi

now=$(date +%s)
if [[ -f "$STAMP" ]] && (( $(cat "$STAMP") - now > RENEW_BEFORE )); then
  log "건너뜀: 설치본 만료 $(date -r "$(cat "$STAMP")" '+%F %T')"
  exit 0
fi

# 잠겨 있으면 키체인의 Apple 계정을 읽지 못한다. DarkWake는 시스템 기능에 Graphics가 없다.
if [[ "$(ioreg -n Root -d1)" != *'"IOConsoleLocked" = No'* || "$(pmset -g systemstate)" != *Graphics* ]]; then
  log "미룸: Mac이 잠겨 있거나 화면이 꺼진 상태"
  exit 0
fi

# Xcode는 아직 유효한 프로파일을 재사용하므로, 이 앱의 캐시 프로파일을 지워 새로 발급받는다.
shopt -s nullglob
for p in "$PROFILES"/*.mobileprovision; do
  if security cms -D -i "$p" | plutil -extract Entitlements.application-identifier raw -o - - | grep -q "\.$BUNDLE_ID$"; then
    rm "$p"
  fi
done

cd "$REPO"
log "빌드 시작"
STAGE="빌드"
xcodegen generate --quiet
xcodebuild -project LiveTrans.xcodeproj -scheme LiveTrans-iOS -configuration Debug \
  -destination "id=$LIVETRANS_DEVICE" -derivedDataPath build/ios \
  -allowProvisioningUpdates -allowProvisioningDeviceRegistration -quiet build
STAGE="설치"
xcrun devicectl device install app --device "$LIVETRANS_DEVICE" "$APP"

expiry=$(profile_expiry "$APP/embedded.mobileprovision")
echo "$expiry" > "$STAMP"
log "설치 완료: 만료 $(date -r "$expiry" '+%F %T')"
