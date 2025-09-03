#!/usr/bin/env bash
# s3_presigned_get.sh - Download S3 presigned URLs safely
# 
# This script downloads files from S3 presigned URLs while avoiding command line
# argument length limits. It supports multiple input methods, resumable downloads,
# automatic retries, and safe filename generation.
#
# SECURITY FEATURES:
# - Validates URLs before processing
# - Sanitizes filenames to prevent path traversal attacks
# - Uses temporary config files to avoid exposing URLs in process lists
# - Limits filename length to prevent filesystem issues
#
# DEPENDENCIES: curl or wget

set -euo pipefail

# Display usage information
usage() {
  cat <<'USAGE'
Usage:
  s3_presigned_get.sh --url "https://...very-long-presigned-url..."
  s3_presigned_get.sh --url-file path/to/url.txt
  echo "https://...long..." | s3_presigned_get.sh --stdin

Options:
  -o, --output PATH         Save to this file (overrides automatic naming)
  -t, --timeout SEC         Network timeout in seconds (default: 60)
  -r, --retries N           Number of retry attempts for failed downloads (default: 3)
  --stdin                   Read URLs from stdin (one per line)
  --url URL                 Download a single URL provided as argument
  --url-file FILE           Read URLs from file (one per line)
  -q, --quiet               Suppress non-error output
  -h, --help                Show this help message

Examples:
  # Download single URL with custom output name
  s3_presigned_get.sh --url "https://bucket.s3.amazonaws.com/file?X-Amz..." -o myfile.zip
  
  # Download multiple URLs from file
  s3_presigned_get.sh --url-file urls.txt
  
  # Pipe URLs and download with custom timeout
  cat urls.txt | s3_presigned_get.sh --stdin --timeout 120

Notes:
  - Presigned URLs contain authentication in query parameters - pass them as-is
  - URLs are processed via config files/stdin to avoid command line length limits
  - Downloads are automatically resumed if interrupted
  - Filenames are sanitized for security and filesystem compatibility
USAGE
}

# Configuration defaults
OUTPUT_PATH=""
TIMEOUT=60
RETRIES=3
INPUT_MODE=""
URL_ARG=""
URL_FILE=""
QUIET=false

# Logging function that respects quiet mode
log() { 
    if ! "$QUIET"; then
        printf '%s\n' "$*" >&2
    fi
}

# Parse command line arguments
while [[ $# -gt 0 ]]; do
    case "$1" in
        -o|--output) 
            OUTPUT_PATH="${2-}"
            shift 2 
            ;;
        -t|--timeout) 
            TIMEOUT="${2-}"
            shift 2 
            ;;
        -r|--retries) 
            RETRIES="${2-}"
            shift 2 
            ;;
        --stdin) 
            INPUT_MODE="stdin"
            shift 
            ;;
        --url) 
            INPUT_MODE="arg"
            URL_ARG="${2-}"
            shift 2 
            ;;
        --url-file) 
            INPUT_MODE="file"
            URL_FILE="${2-}"
            shift 2 
            ;;
        -q|--quiet) 
            QUIET=true
            shift 
            ;;
        -h|--help) 
            usage
            exit 0 
            ;;
        *) 
            echo "Error: Unknown option '$1'" >&2
            usage
            exit 2 
            ;;
    esac
done

# Validate input mode was specified
if [[ -z "${INPUT_MODE}" ]]; then
    echo "Error: Must specify one of --stdin, --url, or --url-file" >&2
    usage
    exit 2
fi

# Detect available download tool
have_command() { 
    command -v "$1" >/dev/null 2>&1
}

DOWNLOADER=""
if have_command curl; then
    DOWNLOADER="curl"
elif have_command wget; then
    DOWNLOADER="wget"
else
    echo "Error: Neither curl nor wget found. Please install one of them." >&2
    exit 1
fi

log "Using $DOWNLOADER for downloads"

# util: trim whitespace and carriage returns
trim_whitespace() { 
    sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e 's/\r$//' <<<"${1-}"
}

# util: convert %XX sequences to bytes and '+' to spaces
url_decode() {
    local encoded_string="${1//+/ }"
    printf '%b' "${encoded_string//%/\\x}"
}

# util: get filename from response-content-disposition parameter in query string
extract_filename_from_query() {
    local query_string="$1"
    local rcd_param disposition_value filename=""
    
    # Look for response-content-disposition parameter
    rcd_param="$(grep -oE '(^|&)response-content-disposition=[^&]*' <<<"$query_string" || true)"
    [[ -z "$rcd_param" ]] && return 1
    
    # Extract value after '=' and URL-decode it
    disposition_value="${rcd_param#*=}"
    disposition_value="$(url_decode "$disposition_value")"
    
    # Try filename*=charset'lang'encoded-value first
    filename="$(sed -nE "s/.*filename\\*=[^']*''([^;]+).*/\\1/p" <<<"$disposition_value")" || true
    
    if [[ -z "$filename" ]]; then
        # Fallback to standard format: filename="value" or filename=value
        filename="$(sed -nE 's/.*filename="?([^";]+)"?.*/\1/p' <<<"$disposition_value")" || true
    fi
    
    [[ -n "$filename" ]] && printf '%s' "$filename" || return 1
}

# util: generate safe filename from URL, query parameters over path
generate_safe_filename() {
    local url="$1"
    local path_part query_part filename=""
    
    # Split URL into path and query components
    if [[ "$url" == *\?* ]]; then
        query_part="${url#*\?}"
        path_part="${url%%\?*}"
    else
        query_part=""
        path_part="$url"
    fi
    
    # First try to extract filename from query parameters
    if [[ -n "$query_part" ]] && filename="$(extract_filename_from_query "$query_part")"; then
        log "Using filename from query parameters: $filename"
    else
        # Fallback: use last path segment
        local base_name="${path_part##*/}"
        filename="$(url_decode "$base_name")"
        [[ -n "$filename" ]] || filename="download"
        log "Using filename from URL path: $filename"
    fi
    
    # Sanitize filenames bad-chars
    local safe_filename
    safe_filename="$(printf '%s' "$filename" | LC_ALL=C tr -cd 'A-Za-z0-9.,_ -' | cut -c1-200)"
    
    # Check non-empty filename
    [[ -z "$safe_filename" ]] && safe_filename="download"
    
    printf '%s' "$safe_filename"
}

# Download function using curl
download_with_curl() {
    local url="$1"
    local config_file
    local exit_code=0
    
    config_file="$(mktemp)"
    
    # Build curl configuration to avoid exposing URL in process list
    {
        printf 'url = "%s"\n' "$url"
        echo "location"
        echo "fail" 
        echo "connect-timeout = ${TIMEOUT}"
        echo "max-time = $(( TIMEOUT * 4 ))"
        echo "retry = ${RETRIES}"
        echo "retry-delay = 2"
        echo "retry-all-errors"
        echo "continue-at = -"
        echo "show-error"
        if "$QUIET"; then
            echo "silent"
        fi
    } >"$config_file"
    
    # Download based on output preference
    if [[ -n "$OUTPUT_PATH" ]]; then
        printf 'output = "%s"\n' "$OUTPUT_PATH" >>"$config_file"
        curl --config "$config_file" || exit_code=$?
    else
        local output_filename
        output_filename="$(generate_safe_filename "$url")"
        printf 'output = "%s"\n' "$output_filename" >>"$config_file"
        curl --config "$config_file" || exit_code=$?
    fi
    
    # Cleanup temporary config file
    rm -f "$config_file"
    return "$exit_code"
}

# Download function using wget
download_with_wget() {
    local url="$1"
    local url_list_file
    local exit_code=0
    
    # Create temp file with URL
    url_list_file="$(mktemp)"
    printf '%s\n' "$url" >"$url_list_file"
    
    # Build wget default arg list
    local wget_args=( 
        "--timeout=${TIMEOUT}" 
        "--tries=${RETRIES}" 
        "--continue"
        "--input-file=${url_list_file}"
    )
    
    # Verbosity control
    if "$QUIET"; then
        wget_args+=("--quiet")
    else
        wget_args+=("--no-verbose")
    fi
    
    # Download based on output preference
    if [[ -n "$OUTPUT_PATH" ]]; then
        wget "${wget_args[@]}" --output-document="$OUTPUT_PATH" || exit_code=$?
    else
        local output_filename
        output_filename="$(generate_safe_filename "$url")"
        wget "${wget_args[@]}" -O "$output_filename" || exit_code=$?
    fi
    
    # Cleanup temp list
    rm -f "$url_list_file"
    return "$exit_code"
}

# Main download dispatcher function
download_url() {
    local url="$1"
    
    if [[ "$DOWNLOADER" == "curl" ]]; then
        download_with_curl "$url"
    else
        download_with_wget "$url"
    fi
}

# Collect URLs based on input mode
declare -a URLS=()

case "$INPUT_MODE" in
    stdin)
        # Verify stdin has data available
        if [[ -t 0 ]]; then
            echo "Error: --stdin specified but no data available on stdin" >&2
            exit 2
        fi
        
        # Read URLs line by line from stdin
        while IFS= read -r line; do
            line="$(trim_whitespace "$line")"
            [[ -z "$line" ]] && continue  # Skip empty lines
            URLS+=("$line")
        done
        ;;
        
    arg)
        URLS+=("$(trim_whitespace "$URL_ARG")")
        ;;
        
    file)
        # Validate file exists and is readable
        if [[ -z "$URL_FILE" || ! -f "$URL_FILE" ]]; then
            echo "Error: URL file '$URL_FILE' not found or not readable" >&2
            exit 2
        fi
        
        # Read URLs line by line from file
        while IFS= read -r line; do
            line="$(trim_whitespace "$line")"
            [[ -z "$line" ]] && continue  # Skip empty lines
            URLS+=("$line")
        done < "$URL_FILE"
        ;;
esac

# Validate we have URLs to process
if [[ ${#URLS[@]} -eq 0 ]]; then
    echo "Error: No valid URLs provided" >&2
    exit 2
fi

log "Processing ${#URLS[@]} URL(s)"

# Main download loop with error handling
failed_downloads=0
for url in "${URLS[@]}"; do
    # Validate URL format
    if [[ ! "$url" =~ ^https?:// ]]; then
        log "Warning: Skipping invalid URL: $url"
        ((failed_downloads++))
        continue
    fi
    
    log "Downloading: ${url%%\?*}$([ "${url}" != "${url%%\?*}" ] && echo "?...")"
    
    if ! download_url "$url"; then
        log "Error: Failed to download $url"
        ((failed_downloads++))
    fi
done

if [[ $failed_downloads -eq 0 ]]; then
    log "All downloads completed successfully"
    
    # Provide extraction instructions for tar.gz files
    if ! "$QUIET"; then
        echo ""
        echo "To extract downloaded tar.gz files:"
        echo "  tar -xzf filename.tar.gz         # Extract to current directory"
        echo "  tar -xzf filename.tar.gz -C dir  # Extract to specific directory"
        echo "  tar -tzf filename.tar.gz         # List contents without extracting"
        echo ""
        echo "Alternative (two-step process):"
        echo "  gunzip filename.tar.gz           # Creates filename.tar"
        echo "  tar -xf filename.tar             # Extract the tar file"
    fi
    
    exit 0
else
    log "Warning: $failed_downloads download(s) failed"
    exit 1
fi
