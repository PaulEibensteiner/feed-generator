#!/bin/bash

extra_choices() {
    if [ "$1" == "choices" ]; then
        echo " "
        exit 0
    fi
}

ROOT_ARGS=("check" "start")
case "$1" in
    choices)
        printf "%s\n" "${ROOT_ARGS[@]}"
        ;;
    check)
        shift
        extra_choices "$@"
        pgrep -x "indexer" > /dev/null && echo "running" || echo "not running"
        ;;
    start)
        shift
        extra_choices "$@"
        cd ../indexer
        cargo run -- \
            --db "ws://$SURREAL_BIND" \
            --username $SURREAL_USER \
            --password $SURREAL_PASS \
            -c /etc/ssl/certs/ca-bundle.crt
        ;;
    *)
        invalid_choice "$1" "${ROOT_ARGS[@]}"
        ;;
esac
