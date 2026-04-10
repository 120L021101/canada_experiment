#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"

# ── Load config ──────────────────────────────────────────────
source experiment.env

# ── Parse arguments ──────────────────────────────────────────
START_RUN=1
END_RUN="$TOTAL_RUNS"
DRY_RUN=false

while [[ $# -gt 0 ]]; do
    case "$1" in
        --start)  START_RUN="$2";  shift 2 ;;
        --end)    END_RUN="$2";    shift 2 ;;
        --dry-run) DRY_RUN=true;   shift   ;;
        *)        echo "Unknown arg: $1"; exit 1 ;;
    esac
done

# ── Helper functions ─────────────────────────────────────────

log() { echo "[$(date '+%H:%M:%S')] $*"; }
log_err() { echo "[$(date '+%H:%M:%S')] ERROR: $*" >&2; }

CLOUDFLARED_BIN=""

ensure_cloudflared() {
    if [[ -n "$CLOUDFLARED_BIN" && -x "$CLOUDFLARED_BIN" ]]; then
        return 0
    fi

    if command -v cloudflared >/dev/null 2>&1; then
        CLOUDFLARED_BIN="$(command -v cloudflared)"
        return 0
    fi

    log "  cloudflared not found, installing..."

    local raw_arch="$(uname -m)"
    local arch=""
    case "$raw_arch" in
        x86_64|amd64)
            arch="amd64"
            ;;
        aarch64|arm64)
            arch="arm64"
            ;;
        *)
            log_err "Unsupported architecture for cloudflared auto-install: $raw_arch"
            return 1
            ;;
    esac

    local tmp_file
    tmp_file="$(mktemp)"
    local download_url="https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-${arch}"

    if command -v curl >/dev/null 2>&1; then
        curl -fsSL "$download_url" -o "$tmp_file"
    elif command -v wget >/dev/null 2>&1; then
        wget -qO "$tmp_file" "$download_url"
    else
        rm -f "$tmp_file"
        log_err "cloudflared missing and neither curl nor wget is available"
        return 1
    fi

    chmod +x "$tmp_file"

    local install_target=""
    if [[ -w /usr/local/bin ]]; then
        install -m 0755 "$tmp_file" /usr/local/bin/cloudflared
        install_target="/usr/local/bin/cloudflared"
    elif command -v sudo >/dev/null 2>&1 && sudo -n true >/dev/null 2>&1; then
        sudo -n install -m 0755 "$tmp_file" /usr/local/bin/cloudflared
        install_target="/usr/local/bin/cloudflared"
    else
        local local_bin_dir="$HOME/.local/bin"
        mkdir -p "$local_bin_dir"
        install -m 0755 "$tmp_file" "$local_bin_dir/cloudflared"
        install_target="$local_bin_dir/cloudflared"
    fi

    rm -f "$tmp_file"

    if [[ ! -x "$install_target" ]]; then
        log_err "cloudflared installation failed"
        return 1
    fi

    CLOUDFLARED_BIN="$install_target"
    log "  ✓ cloudflared installed at $CLOUDFLARED_BIN"
}

relay_ssh() {
    local cmd="$1"
    local tout="${2:-30}"
    timeout "$tout" sshpass -p "$RELAY_PASS" ssh -o StrictHostKeyChecking=no \
        -o ConnectTimeout=10 -o ServerAliveInterval=5 \
        "$RELAY_HOST" "$cmd" 2>/dev/null || true
}

pub_ssh() {
    local cmd="$1"
    local tout="${2:-30}"
    timeout "$tout" sshpass -p "$PUB_PASS" ssh -o StrictHostKeyChecking=no \
        -o ConnectTimeout=10 -o ServerAliveInterval=5 \
        -p "$PUB_PORT" "$PUB_HOST" "$cmd" 2>/dev/null || true
}

collect_scp() {
    # SCP a local directory to the collection host via cloudflared proxy
    local src="$1"
    local dest="$2"
    ensure_cloudflared || return 1
    local proxy_cmd="$CLOUDFLARED_BIN access ssh --hostname ssh.nitindermohan.com"
    sshpass -p "$COLLECT_PASS" scp -r \
        -o StrictHostKeyChecking=no \
        -o "ProxyCommand=$proxy_cmd" \
        "$src" "$COLLECT_HOST:$dest" 2>/dev/null
}

collect_ssh() {
    # Run a command on the collection host via cloudflared proxy
    local cmd="$1"
    local tout="${2:-30}"
    ensure_cloudflared || return 1
    local proxy_cmd="$CLOUDFLARED_BIN access ssh --hostname ssh.nitindermohan.com"
    timeout "$tout" sshpass -p "$COLLECT_PASS" ssh \
        -o StrictHostKeyChecking=no \
        -o "ProxyCommand=$proxy_cmd" \
        "$COLLECT_HOST" "$cmd" 2>/dev/null || true
}

auto_detect_ips() {
    # Auto-detect subscriber interface IPs if not set in experiment.env
    if [[ -z "$SUB_IP_1" ]]; then
        SUB_IP_1=$(ip -4 addr show "$SUB_INTERFACE_1" 2>/dev/null \
            | grep -oP 'inet \K[\d.]+' | head -1 || echo "")
    fi
    if [[ -z "$SUB_IP_2" ]]; then
        SUB_IP_2=$(ip -4 addr show "$SUB_INTERFACE_2" 2>/dev/null \
            | grep -oP 'inet \K[\d.]+' | head -1 || echo "")
    fi
    if [[ -z "$SUB_IP_1" || -z "$SUB_IP_2" ]]; then
        log_err "Cannot detect IPs for $SUB_INTERFACE_1 / $SUB_INTERFACE_2"
        log_err "Set SUB_IP_1 and SUB_IP_2 in experiment.env"
        exit 1
    fi
    log "Subscriber IPs: $SUB_INTERFACE_1=$SUB_IP_1, $SUB_INTERFACE_2=$SUB_IP_2"
}

generate_subscriber_config() {
    # Generate subscriber YAML with detected IPs (heredoc, no sed)
    local config_out="$RESULT_DIR/_active_subscriber_config.yaml"
    cat > "$config_out" <<EOF
max_idle_timeout: 30000
enable_multipath: true
multipath_moq_level: 2
active_connection_id_limit: 8
initial_max_streams_uni: 10000
initial_max_streams_bidi: 100
initial_max_data: 50000000
initial_max_stream_data_bidi_local: 100000
initial_max_stream_data_bidi_remote: 100000
initial_max_stream_data_uni: 5000000
multipath_algorithm: "mpmoq"
frames_per_gop: 50
multipath_paths: ["${SUB_INTERFACE_1}", "${SUB_INTERFACE_2}"]
multipath_local_addresses:
  - "${SUB_IP_1}:0"
  - "${SUB_IP_2}:0"
multipath_remote_addresses:
  - "${RELAY_HOST##*@}:${RELAY_PORT}"
  - "${RELAY_HOST##*@}:${RELAY_PORT}"
EOF
    echo "$config_out"
}

cleanup_all() {
    log "  Cleaning up all machines..."
    # Kill relay processes
    relay_ssh 'pkill -f tquic_moq_relay 2>/dev/null; pkill -f "tcpdump.*4443" 2>/dev/null; true'
    # Kill publisher processes
    pub_ssh 'pkill -f tquic_moq_publisher 2>/dev/null; pkill -f "tcpdump.*4443" 2>/dev/null; true'
    # Kill local subscriber container
    docker rm -f moq-sub 2>/dev/null || true
    # Kill local tcpdump (may need sudo)
    pkill -f "tcpdump.*4443" 2>/dev/null || sudo pkill -f "tcpdump.*4443" 2>/dev/null || true
    sleep 3
}

check_connectivity() {
    log "Checking connectivity..."
    local ok=true

    # Check relay
    local relay_check
    relay_check=$(relay_ssh "echo relay_ok")
    if [[ "$relay_check" == *"relay_ok"* ]]; then
        log "  ✓ Relay reachable"
    else
        log_err "  ✗ Cannot reach relay ($RELAY_HOST)"
        ok=false
    fi

    # Check publisher
    local pub_check
    pub_check=$(pub_ssh "echo pub_ok")
    if [[ "$pub_check" == *"pub_ok"* ]]; then
        log "  ✓ Publisher reachable"
    else
        log_err "  ✗ Cannot reach publisher ($PUB_HOST:$PUB_PORT)"
        ok=false
    fi

    # Check collection host dependency
    if [[ -n "${COLLECT_HOST:-}" ]]; then
        if ensure_cloudflared; then
            log "  ✓ cloudflared available: $CLOUDFLARED_BIN"
        else
            log_err "  ✗ cloudflared unavailable and auto-install failed"
            ok=false
        fi
    fi

    # Check Docker image — pull from registry, with architecture awareness
    local host_arch
    host_arch=$(uname -m)
    local img_arch
    img_arch=$(docker inspect --format '{{.Architecture}}' "$SUB_IMAGE" 2>/dev/null || echo "none")

    # Check if cached image already matches host architecture
    local arch_match=false
    if [[ "$host_arch" == "x86_64" && "$img_arch" == "amd64" ]] || \
       [[ "$host_arch" == "aarch64" && "$img_arch" == "arm64" ]]; then
        arch_match=true
    fi

    if [[ "$arch_match" == true ]]; then
        log "  ✓ Docker image $SUB_IMAGE exists locally (arch: $img_arch)"
    else
        log "  Pulling Docker image $SUB_IMAGE ..."
        if docker pull "$SUB_IMAGE" >/dev/null 2>&1; then
            log "  ✓ Docker image $SUB_IMAGE pulled"
        elif docker image inspect "$SUB_IMAGE" >/dev/null 2>&1; then
            log "  ✓ Docker image $SUB_IMAGE exists locally (pull failed, using cached)"
        else
            log_err "  ✗ Docker image $SUB_IMAGE not found. docker login ghcr.io first, or run build_subscriber_image.sh."
            ok=false
        fi
    fi

    # Check subscriber interfaces
    if ip link show "$SUB_INTERFACE_1" >/dev/null 2>&1; then
        log "  ✓ Interface $SUB_INTERFACE_1 exists"
    else
        log_err "  ✗ Interface $SUB_INTERFACE_1 not found"
        ok=false
    fi
    if ip link show "$SUB_INTERFACE_2" >/dev/null 2>&1; then
        log "  ✓ Interface $SUB_INTERFACE_2 exists"
    else
        log_err "  ✗ Interface $SUB_INTERFACE_2 not found"
        ok=false
    fi

    # Check relay binary exists
    local relay_bin_check
    relay_bin_check=$(relay_ssh "test -x $RELAY_REPO/$RELAY_BINARY && echo bin_ok")
    if [[ "$relay_bin_check" == *"bin_ok"* ]]; then
        log "  ✓ Relay binary exists"
    else
        log_err "  ✗ Relay binary not found at $RELAY_REPO/$RELAY_BINARY"
        ok=false
    fi

    # Check publisher binary + video
    local pub_bin_check
    pub_bin_check=$(pub_ssh "test -x $PUB_REPO/$PUB_BINARY && test -f $PUB_VIDEO && echo bin_ok")
    if [[ "$pub_bin_check" == *"bin_ok"* ]]; then
        log "  ✓ Publisher binary + video exist"
    else
        log_err "  ✗ Publisher binary or video missing"
        ok=false
    fi

    if [[ "$ok" == false ]]; then
        log_err "Pre-flight checks failed. Fix issues above and retry."
        exit 1
    fi
    log "All pre-flight checks passed."
}

# ── Run a single experiment ──────────────────────────────────

run_single() {
    local run_id="$1"
    local run_dir="$RESULT_DIR/run_$(printf '%03d' "$run_id")"
    local relay_result_dir="$RELAY_REPO/experiment_results/run_$(printf '%03d' "$run_id")"
    local pub_result_dir="$PUB_REPO/experiment_results/run_$(printf '%03d' "$run_id")"

    mkdir -p "$run_dir"

    log "╔══════════════════════════════════════════════╗"
    log "║  Run $run_id / $END_RUN"
    log "║  Output: $run_dir"
    log "╚══════════════════════════════════════════════╝"

    local run_start
    run_start=$(date +%s)

    # Step 0: cleanup
    cleanup_all

    # Step 1: Start relay
    log "  [1/6] Starting relay..."
    relay_ssh "mkdir -p $relay_result_dir; cd $RELAY_REPO; \
        nohup tcpdump -i $RELAY_INTERFACE -w $relay_result_dir/relay_capture.pcap udp port $RELAY_PORT > /dev/null 2>&1 </dev/null & \
        sleep 1; \
        nohup $RELAY_REPO/$RELAY_BINARY --quic-config=$RELAY_REPO/$RELAY_CONFIG \
            --monitoring-out=$relay_result_dir/relay_monitoring.csv \
            > $relay_result_dir/relay.log 2>&1 </dev/null & \
        sleep 2; echo relay_started; exit 0" 15

    # Verify relay started
    sleep 3
    local relay_pid
    relay_pid=$(relay_ssh "pgrep -f tquic_moq_relay || echo ''")
    if [[ -z "$relay_pid" ]]; then
        log_err "  Relay failed to start. Skipping run $run_id."
        echo "RELAY_START_FAILED" > "$run_dir/STATUS"
        return 1
    fi
    log "  Relay started (pid: $relay_pid)"

    # Step 2: Start subscriber container
    log "  [2/6] Starting subscriber (Docker)..."
    local active_config
    active_config=$(generate_subscriber_config)
    local abs_config
    abs_config="$(cd "$(dirname "$active_config")" && pwd)/$(basename "$active_config")"
    local abs_run_dir
    abs_run_dir="$(cd "$run_dir" && pwd)"

    docker run -d --name moq-sub \
        --network host \
        -v "$abs_config:/config/subscriber_config.yaml:ro" \
        -v "$abs_run_dir:/results" \
        "$SUB_IMAGE" \
        --quic-config=/config/subscriber_config.yaml \
        $SVC_ENABLED \
        --video-out=/results/received.264 \
        --monitoring-out=/results/frames_monitoring.csv \
        --frames-out=/results/frames \
        > /dev/null 2>&1

    sleep 5

    # Verify subscriber is running
    if ! docker ps --format '{{.Names}}' | grep -q moq-sub; then
        log_err "  Subscriber container not running. Logs:"
        docker logs moq-sub 2>&1 | tail -10
        echo "SUBSCRIBER_START_FAILED" > "$run_dir/STATUS"
        cleanup_all
        return 1
    fi
    log "  Subscriber container running"

    # Step 3: Start subscriber-side tcpdump (best-effort, may need sudo)
    log "  [3/6] Starting subscriber tcpdump..."
    local sub_tcpdump_pid=""
    if tcpdump -i any -w "$abs_run_dir/subscriber_capture.pcap" udp port "$RELAY_PORT" > /dev/null 2>&1 & then
        sub_tcpdump_pid=$!
    elif sudo -n tcpdump -i any -w "$abs_run_dir/subscriber_capture.pcap" udp port "$RELAY_PORT" > /dev/null 2>&1 & then
        sub_tcpdump_pid=$!
    else
        log "  Warning: tcpdump failed (no permissions), skipping subscriber pcap"
    fi
    sleep 1

    # Step 4: Start publisher
    log "  [4/6] Starting publisher..."
    pub_ssh "mkdir -p $pub_result_dir; cd $PUB_REPO; \
        nohup tcpdump -i $PUB_INTERFACE -w $pub_result_dir/publisher_capture.pcap udp port $RELAY_PORT > /dev/null 2>&1 </dev/null & \
        sleep 1; \
        ENABLE_RATE_CONTROL=1 RUST_LOG=info \
        nohup $PUB_REPO/$PUB_BINARY \
            --quic-config=$PUB_REPO/$PUB_CONFIG \
            $PUB_VIDEO --svc --loop $PUB_LOOP_COUNT \
            > $pub_result_dir/publisher.log 2>&1 </dev/null & \
        sleep 1; echo pub_started; exit 0" 15
    sleep 2

    # Verify publisher started
    local pub_pid
    pub_pid=$(pub_ssh "pgrep -f tquic_moq_publisher || echo ''")
    if [[ -z "$pub_pid" ]]; then
        log_err "  Publisher failed to start."
        echo "PUBLISHER_START_FAILED" > "$run_dir/STATUS"
        cleanup_all
        return 1
    fi
    log "  Publisher started (pid: $pub_pid)"

    # Step 5: Wait for publisher to finish (use wall clock time)
    log "  [5/6] Waiting for publisher (timeout ${PUBLISHER_TIMEOUT}s)..."
    local wait_start
    wait_start=$(date +%s)
    while true; do
        local elapsed=$(( $(date +%s) - wait_start ))
        if [[ $elapsed -ge $PUBLISHER_TIMEOUT ]]; then
            log "  Publisher timed out after ${PUBLISHER_TIMEOUT}s, killing..."
            pub_ssh "pkill -f tquic_moq_publisher 2>/dev/null; true"
            break
        fi
        local still_running
        still_running=$(pub_ssh "pgrep -f tquic_moq_publisher || echo ''")
        if [[ -z "$still_running" ]]; then
            log "  Publisher finished after ~${elapsed}s"
            break
        fi
        sleep 10
    done

    # Step 6: Grace period for subscriber to finish receiving
    log "  [6/6] Grace period (${SUBSCRIBER_GRACE}s)..."
    sleep "$SUBSCRIBER_GRACE"

    # ── Collect results ──────────────────────────────────────

    log "  Collecting results..."

    # Save subscriber Docker logs
    docker logs moq-sub > "$run_dir/subscriber.log" 2>&1 || true

    # Stop subscriber
    docker stop moq-sub --timeout 5 2>/dev/null || true
    docker rm -f moq-sub 2>/dev/null || true

    # Stop subscriber tcpdump
    if [[ -n "${sub_tcpdump_pid:-}" ]]; then
        kill "$sub_tcpdump_pid" 2>/dev/null || sudo -n kill "$sub_tcpdump_pid" 2>/dev/null || true
    fi

    # Stop relay + collect
    relay_ssh "pkill -f tquic_moq_relay 2>/dev/null; pkill -f 'tcpdump.*4443' 2>/dev/null; true"
    # Fetch relay log
    local relay_log
    relay_log=$(relay_ssh "cat $relay_result_dir/relay.log 2>/dev/null")
    echo "$relay_log" > "$run_dir/relay.log"
    # Fetch relay monitoring CSV
    local relay_csv
    relay_csv=$(relay_ssh "cat $relay_result_dir/relay_monitoring.csv 2>/dev/null")
    [[ -n "$relay_csv" ]] && echo "$relay_csv" > "$run_dir/relay_monitoring.csv"
    # Fetch relay pcap via scp
    sshpass -p "$RELAY_PASS" scp -o StrictHostKeyChecking=no \
        "$RELAY_HOST:$relay_result_dir/relay_capture.pcap" \
        "$run_dir/relay_capture.pcap" 2>/dev/null || log "  Warning: failed to fetch relay pcap"

    # Stop publisher + collect
    pub_ssh "pkill -f tquic_moq_publisher 2>/dev/null; pkill -f 'tcpdump.*4443' 2>/dev/null; true"
    # Fetch publisher log
    local pub_log
    pub_log=$(pub_ssh "cat $pub_result_dir/publisher.log 2>/dev/null")
    echo "$pub_log" > "$run_dir/publisher.log"
    # Fetch publisher pcap via scp
    sshpass -p "$PUB_PASS" scp -o StrictHostKeyChecking=no \
        -P "$PUB_PORT" \
        "$PUB_HOST:$pub_result_dir/publisher_capture.pcap" \
        "$run_dir/publisher_capture.pcap" 2>/dev/null || log "  Warning: failed to fetch publisher pcap"

    # Cleanup remote temp dirs
    relay_ssh "rm -rf $relay_result_dir"
    pub_ssh "rm -rf $pub_result_dir"

    # ── Validate results ─────────────────────────────────────

    local run_end
    run_end=$(date +%s)
    local duration=$((run_end - run_start))

    local status="OK"
    local frame_csv="$run_dir/frames_monitoring.csv"
    if [[ -f "$frame_csv" ]]; then
        local lines
        lines=$(wc -l < "$frame_csv")
        log "  ✓ frames_monitoring.csv: $lines lines"
    else
        log "  ✗ frames_monitoring.csv missing"
        status="MISSING_FRAMES_CSV"
    fi

    if [[ -f "$run_dir/received.264" ]]; then
        local size
        size=$(stat -c%s "$run_dir/received.264" 2>/dev/null || echo 0)
        log "  ✓ received.264: $(( size / 1024 ))KB"
    else
        log "  ✗ received.264 missing"
        status="MISSING_VIDEO"
    fi

    if [[ -f "$run_dir/subscriber_capture.pcap" ]]; then
        local pcap_size
        pcap_size=$(stat -c%s "$run_dir/subscriber_capture.pcap" 2>/dev/null || echo 0)
        log "  ✓ subscriber pcap: $(( pcap_size / 1024 ))KB"
    else
        log "  ✗ subscriber pcap missing"
    fi

    echo "$status" > "$run_dir/STATUS"
    log "  Run $run_id complete: $status (${duration}s)"
    echo "$run_id,$status,$duration" >> "$RESULT_DIR/run_log.csv"

    # ── Forward results to collection host ────────────────────
    if [[ -n "${COLLECT_HOST:-}" ]]; then
        local run_tag
        run_tag="run_$(printf '%03d' "$run_id")"
        log "  Forwarding $run_tag to $COLLECT_HOST:$COLLECT_DIR ..."
        collect_ssh "mkdir -p $COLLECT_DIR" 15
        if collect_scp "$run_dir" "$COLLECT_DIR/"; then
            log "  ✓ Forwarded $run_tag"
        else
            log "  ✗ Warning: failed to forward $run_tag (will remain local)"
        fi
    fi
}

# ── Main ─────────────────────────────────────────────────────

main() {
    log "╔══════════════════════════════════════════════════════╗"
    log "║  Multipath MoQ Experiment                           ║"
    log "║  Runs: $START_RUN → $END_RUN                              ║"
    log "╚══════════════════════════════════════════════════════╝"

    mkdir -p "$RESULT_DIR"

    # Pre-flight
    check_connectivity
    auto_detect_ips
    generate_subscriber_config > /dev/null

    if [[ "$DRY_RUN" == true ]]; then
        log "Dry run complete. All checks passed."
        exit 0
    fi

    # Initialize run log
    if [[ ! -f "$RESULT_DIR/run_log.csv" ]]; then
        echo "run_id,status,duration_s" > "$RESULT_DIR/run_log.csv"
    fi

    # Main loop
    local success=0
    local fail=0
    for run_id in $(seq "$START_RUN" "$END_RUN"); do
        if run_single "$run_id"; then
            success=$((success + 1))
        else
            fail=$((fail + 1))
        fi

        # Inter-run gap (skip after last)
        if [[ "$run_id" -lt "$END_RUN" ]]; then
            log "  Waiting ${INTER_RUN_GAP}s before next run..."
            sleep "$INTER_RUN_GAP"
        fi
    done

    # Final cleanup
    cleanup_all

    log ""
    log "════════════════════════════════════════════════"
    log "  EXPERIMENT COMPLETE"
    log "  Successful: $success / $((success + fail))"
    log "  Failed:     $fail / $((success + fail))"
    log "  Results:    $RESULT_DIR"
    log "════════════════════════════════════════════════"

    # ── Forward run_log.csv + experiment.log to collection host ──
    if [[ -n "${COLLECT_HOST:-}" ]]; then
        log "  Forwarding summary files to collection host..."
        collect_ssh "mkdir -p $COLLECT_DIR" 15
        collect_scp "$RESULT_DIR/run_log.csv" "$COLLECT_DIR/run_log.csv" || true
        [[ -f "$SCRIPT_DIR/experiment.log" ]] && \
            collect_scp "$SCRIPT_DIR/experiment.log" "$COLLECT_DIR/experiment.log" || true
        log "  ✓ Summary files forwarded"

        # Clean up local results on Canada node after successful forward
        log "  Cleaning up local results on this machine..."
        rm -rf "$RESULT_DIR"
        log "  ✓ Local results cleaned"
    fi
}

main "$@"
