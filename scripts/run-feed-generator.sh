#!/bin/bash

extra_choices() {
    if [ "$1" == "choices" ]; then
        echo " "
        exit 0
    fi
}

extra_choices "$@"
cd ..
uv run flask run