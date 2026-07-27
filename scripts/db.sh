#!/bin/bash

extra_choices() {
    if [ "$1" == "choices" ]; then
        echo " "
        exit 0
    fi
}

ROOT_ARGS=("bg" "fg" "stop" "check")
SURREAL_COMMAND="surreal start \
    --user $SURREAL_USER \
    --pass $SURREAL_PASS \
    --bind $SURREAL_BIND \
    rocksdb://$SURREAL_DATA_DIR"
mkdir -p "$SURREAL_DATA_DIR"
case "$1" in
    choices)
        printf "%s\n" "${ROOT_ARGS[@]}"
        ;;
    check)
        shift
        extra_choices "$@"
        echo 'Checking SurrealDB health...' && curl -sf "$SURREAL_BIND/health" && echo 'SURREAL running' || echo 'SURREAL down'
        ;;
    bg)
        shift
        extra_choices "$@"
        echo "Starting SurrealDB in background..."
        $SURREAL_COMMAND >/dev/null 2>&1 &
        # SurrealDB is usually up well under a second on rocksdb.
        for i in {1..30}; do
        if curl -sf http://$SURREAL_BIND/health >/dev/null 2>&1; then
            echo "SurrealDB is up at ws://$SURREAL_BIND"
            exit 0
        fi
        sleep 0.2
        done
        echo "SurrealDB did not become healthy in time; check the log:" >&2
        echo "  $(realpath "$SURREAL_DATA_DIR.log")" >&2
        exit 1
        ;;
    fg)
        shift
        extra_choices "$@"
        echo "Starting SurrealDB in foreground..."
        $SURREAL_COMMAND
        ;;
    stop)
        shift
        extra_choices "$@"
        pkill -f "surreal start --user root --pass surrealroot" && \
                echo "SurrealDB stopped." || echo "SurrealDB was not running."
        ;;
    *)
        invalid_choice "$1" "${ROOT_ARGS[@]}"
        ;;
esac
