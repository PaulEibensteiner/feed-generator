#!/bin/bash

invalid_choice() {
    local bad_arg="$1"
    shift # Remove the bad argument, leaving only the valid choices in $@
    local valid_options=("$@")
    
    # Format the valid options as a clean, pipe-separated string
    local formatted_options
    formatted_options=$(IFS="|"; echo "${valid_options[*]}")
    
    echo "Error: Invalid choice '$bad_arg'." >&2
    echo "Valid options are: {$formatted_options}" >&2
    exit 1
}

extra_choices() {
    if [ "$1" == "choices" ]; then
        echo " "
        exit 0
    fi
}

# --- Level 3: Database Create Handlers ---
DB_CREATE_ARGS=("postgres" "mysql" "redis")
handle_db_create() {
    case "$1" in
        choices)
            printf "%s\n" "${DB_CREATE_ARGS[@]}"
            exit 0
            ;;
        postgres|mysql|redis)
            shift
            extra_choices "$@" 
            echo "Creating a $1 database..."
            ;;
        *)
            invalid_choice "$1" "${DB_CREATE_ARGS[@]}"
            ;;
    esac
}

# --- Level 2: Database Handlers ---
DB_ARGS=("list" "create")
handle_database() {
    case "$1" in
        choices)
            printf "%s\n" "${DB_ARGS[@]}"
            exit 0
            ;;
        list)
            shift
            extra_choices "$@" 
            echo "Listing all databases..."
            ;;
        create)
            shift
            handle_db_create "$@"
            ;;
        *)
            invalid_choice "$1" "${DB_ARGS[@]}"
            ;;
    esac
}

# --- Level 1: Root Router ---
ROOT_ARGS=("database" "server")
case "$1" in
    choices)
        printf "%s\n" "${ROOT_ARGS[@]}"
        exit 0
        ;;
    database)
        shift
        handle_database "$@"
        ;;
    server)
        shift
        extra_choices "$@"
        echo "Server logic goes here..."
        ;;
    *)
        invalid_choice "$1" "${ROOT_ARGS[@]}"
        ;;
esac