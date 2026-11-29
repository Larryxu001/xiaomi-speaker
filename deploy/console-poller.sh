#!/bin/sh
# Polls the XiaoAI console every CHECK_INTERVAL seconds and:
#   1. pulls the current agent.yaml; if it changed, writes it and restarts
#      the agent via start-agent.sh
#   2. pulls at most one due announcement and reads it aloud with the
#      native TTS script, then acknowledges it
#   3. reports back a short status line + the agent's recent log tail
#
# Deliberately speaks plain text over HTTP, not JSON: this device's BusyBox
# has curl and ash but no jq, python, base64, or openssl. Every console
# endpoint this script calls returns either a raw file body or one line.
#
# Started from /data/init.sh; safe to run forever, never writes to the
# read-only root filesystem.
set -u

CONSOLE_URL=${XIAOAI_CONSOLE_URL:-}
DEVICE_TOKEN=${XIAOAI_DEVICE_TOKEN:-}
CHECK_INTERVAL=${XIAOAI_CONSOLE_POLL_INTERVAL:-20}
AGENT_HOME=${XIAOAI_AGENT_HOME:-/data/open-xiaoai}
AGENT_CONFIG=$AGENT_HOME/agent.yaml
AGENT_LOG=${XIAOAI_AGENT_LOG:-/tmp/xiaoai-agent.log}
LOG_MAX_BYTES=1048576  # logs are in RAM: keep each under 1 MB
ATTEMPT_MAX=3          # tries at speaking one announcement before moving on
LAUNCHER=$AGENT_HOME/start-agent.sh
STATE_DIR=/tmp/xiaoai-console-poller
NEW_CONFIG=$STATE_DIR/agent.yaml.new
APPLIED=$AGENT_HOME/agent.yaml.applied

log() {
    printf '%s\n' "console-poller: $*"
}

[ -n "$CONSOLE_URL" ] || { log "XIAOAI_CONSOLE_URL not set; exiting"; exit 1; }
[ -n "$DEVICE_TOKEN" ] || { log "XIAOAI_DEVICE_TOKEN not set; exiting"; exit 1; }

mkdir -p "$STATE_DIR"

# Single instance: init.sh at boot and push-console-poller.sh may both start
# us; the PID file also lets the push script stop exactly this process.
PID_FILE=$STATE_DIR/poller.pid
old_pid=$(cat "$PID_FILE" 2>/dev/null || true)
if [ -n "$old_pid" ] && [ "$old_pid" != "$$" ] && kill -0 "$old_pid" 2>/dev/null; then
    log "already running as PID $old_pid; exiting"
    exit 0
fi
echo "$$" > "$PID_FILE"

sync_config() {
    rm -f "$NEW_CONFIG"
    # -f: on any HTTP error (403, 500, proxy page) curl fails instead of
    # handing us an error body that would overwrite a working agent.yaml.
    curl -sf -m 10 -H "X-Device-Token: $DEVICE_TOKEN" -o "$NEW_CONFIG" "$CONSOLE_URL/api/device/config.yaml" || return 1
    [ -s "$NEW_CONFIG" ] || return 1
    # Sanity check: a real config always has these top-level sections.
    grep -q '^runtime:' "$NEW_CONFIG" && grep -q '^llm:' "$NEW_CONFIG" || return 1
    # APPLIED is the config the agent was last restarted with successfully;
    # comparing against it (not agent.yaml) means a failed restart, e.g. one
    # that collided with a manual start, is retried on the next poll.
    if [ -f "$APPLIED" ] && cmp -s "$NEW_CONFIG" "$APPLIED"; then
        return 0  # unchanged and already running with it
    fi
    log "new config received; writing and restarting agent"
    cp "$NEW_CONFIG" "$AGENT_CONFIG"
    chmod 600 "$AGENT_CONFIG"  # contains API keys
    if "$LAUNCHER" restart >>"$STATE_DIR/restart.log" 2>&1 && "$LAUNCHER" status >/dev/null 2>&1; then
        cp "$NEW_CONFIG" "$APPLIED"
        chmod 600 "$APPLIED"
        log "agent restarted with the new config"
    else
        log "agent restart failed; will retry next poll ($(tail -n 1 "$STATE_DIR/restart.log" 2>/dev/null))"
    fi
}

handle_announcement() {
    line=$(curl -sf -m 10 -H "X-Device-Token: $DEVICE_TOKEN" "$CONSOLE_URL/api/device/announcement") || return 0
    [ -n "$line" ] || return 0
    ann_id=${line%%	*}
    text=${line#*	}
    [ "$ann_id" = "$line" ] && return 0  # no tab found, malformed; skip
    log "announcement #$ann_id: $text"
    if [ -x "$AGENT_HOME/say.sh" ]; then
        # --queued: spoken piece by piece, so a conversation started in the
        # middle leaves the rest in /tmp/xiaoai-resume.txt instead of
        # throwing it away (see resume_cut_briefing below).
        "$AGENT_HOME/say.sh" --queued "$text" >/dev/null 2>&1
    else
        /usr/sbin/tts_play.sh --notify-pns "$text" >/dev/null 2>&1
    fi
    spoken=$?
    # 3 = the listener started talking to the speaker. They heard part of it
    # and the rest is waiting, so this one counts as delivered.
    [ "$spoken" = 3 ] && spoken=0
    # Acknowledging means "the listener heard this". Three morning briefings
    # were acknowledged while the speaker stayed silent, because the ack was
    # sent whatever happened. A failed one is retried on the next poll and,
    # after ATTEMPT_MAX tries, acknowledged anyway with a line saying so, so
    # one unspeakable text cannot block every announcement behind it.
    tries_file=$STATE_DIR/tries.$ann_id
    if [ "$spoken" != 0 ]; then
        tries=$(( $(cat "$tries_file" 2>/dev/null || echo 0) + 1 ))
        echo "$tries" > "$tries_file"
        if [ "$tries" -lt "$ATTEMPT_MAX" ]; then
            log "announcement #$ann_id was not spoken (attempt $tries); will retry"
            return 0
        fi
        log "announcement #$ann_id could not be spoken after $tries attempts; giving up"
    fi
    rm -f "$tries_file"
    curl -s -m 10 -H "X-Device-Token: $DEVICE_TOKEN" -X POST "$CONSOLE_URL/api/device/announcement/$ann_id/ack" >/dev/null 2>&1
}

# Wake replies ("我在", "在呢"...) in the chosen voice: the firmware plays
# /usr/share/sound-vendor/<vendor>/wakeup_*.wav on the wake word. When the
# voice changes, fetch matching clips into /tmp and bind-mount them over the
# originals (nothing on the read-only rootfs changes; a reboot or the native
# voice restores the factory clips).
WAKE_CLIPS="wakeup_wozai.wav wakeup_zai_01.wav wakeup_zai_02.wav wakeup_ei_01.wav wakeup_ei_02.wav"
sync_wake_clips() {
    sig=$(curl -sf -m 10 -H "X-Device-Token: $DEVICE_TOKEN" "$CONSOLE_URL/api/device/voice") || return 0
    [ -n "$sig" ] || return 0
    [ "$sig" = "$(cat "$STATE_DIR/wake.sig" 2>/dev/null)" ] && return 0
    wake_dir=$STATE_DIR/wake
    mkdir -p "$wake_dir"
    if [ "$sig" != "native" ]; then
        for n in $WAKE_CLIPS; do
            curl -sf -m 30 -H "X-Device-Token: $DEVICE_TOKEN" -o "$wake_dir/$n.new" "$CONSOLE_URL/api/device/wake/$n" \
                || { log "wake clip $n not available; keeping current clips"; return 0; }
        done
    fi
    for f in /usr/share/sound-vendor/*/wakeup_*.wav; do
        grep -q " $f " /proc/mounts && umount "$f" 2>/dev/null
    done
    if [ "$sig" != "native" ]; then
        for n in $WAKE_CLIPS; do mv "$wake_dir/$n.new" "$wake_dir/$n"; done
        for d in /usr/share/sound-vendor/*; do
            for n in $WAKE_CLIPS; do
                [ -f "$d/$n" ] && mount --bind "$wake_dir/$n" "$d/$n"
            done
        done
    fi
    echo "$sig" > "$STATE_DIR/wake.sig"
    log "wake clips now use voice: $sig"
}

# Keep the newest lines of a log that grew past the limit. The writer has
# the file open in append mode, so it is rewritten in place, not replaced.
trim_log() {
    [ -f "$1" ] || return 0
    size=$(wc -c <"$1" 2>/dev/null || echo 0)
    [ "$size" -gt "$LOG_MAX_BYTES" ] || return 0
    tail -n 2000 "$1" >"$STATE_DIR/trim.tmp" 2>/dev/null && cat "$STATE_DIR/trim.tmp" >"$1"
    rm -f "$STATE_DIR/trim.tmp"
}

report_status() {
    trim_log "$AGENT_LOG"
    trim_log /tmp/xiaoai-console-poller.log
    trim_log /tmp/xiaoai-agent-launcher.log
    agent_status=$("$LAUNCHER" status 2>&1)
    tail_log=""
    # Last 80 info/warning/error lines (the agent logs in Chinese); debug
    # detail, if enabled, would crowd them out.
    [ -r "$AGENT_LOG" ] && tail_log=$(tail -n 800 "$AGENT_LOG" 2>/dev/null | grep -E " (信息|警告|错误) " | tail -n 80)
    {
        printf 'agent: %s\n' "$agent_status"
        printf '--- recent log ---\n'
        printf '%s\n' "$tail_log"
    } | curl -s -m 10 -H "X-Device-Token: $DEVICE_TOKEN" -X POST --data-binary @- \
        "$CONSOLE_URL/api/device/status" >/dev/null 2>&1
}

# What a conversation cut off is read out once the conversation is over.
# say.sh keeps the unsaid part in /tmp/xiaoai-resume.txt; the agent holds it
# back while it is listening, and deletes it when the listener says to stop.
resume_cut_briefing() {
    [ -s /tmp/xiaoai-resume.txt ] || return 0
    [ -f /tmp/xiaoai-briefing-hold ] && return 0   # still in a conversation
    [ -f /tmp/xiaoai-resume-paused ] && return 0   # "暂停": waits for "继续"
    [ -x "$AGENT_HOME/say.sh" ] || return 0
    log "接着念被打断的播报"
    "$AGENT_HOME/say.sh" --resume >/dev/null 2>&1
}

log "starting; console=$CONSOLE_URL interval=${CHECK_INTERVAL}s"
while true; do
    sync_config
    sync_wake_clips
    handle_announcement
    resume_cut_briefing
    report_status
    sleep "$CHECK_INTERVAL"
done
