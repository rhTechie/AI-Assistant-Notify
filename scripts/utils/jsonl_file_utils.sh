#!/usr/bin/env bash

# Read the byte range [start, end) even if the writer has appended since stat.
jsonl_read_range() {
    local file="$1" start="$2" end="$3"
    dd if="$file" iflag=skip_bytes,count_bytes skip="$start" \
        count="$((end - start))" status=none
}

# Sample the same prefix before and after an append. The last sample ends at
# the captured size, regardless of the size of the file when it is opened.
jsonl_prefix_fingerprint() {
    local file="$1" size="$2"
    if (( size <= 8192 )); then
        jsonl_read_range "$file" 0 "$size" | cksum
    else
        {
            jsonl_read_range "$file" 0 4096 &&
                jsonl_read_range "$file" "$((size - 4096))" "$size"
        } | cksum
    fi
}

# Advance only through newline-terminated records. Leaving the cursor before
# an unfinished record allows it to be read again when its newline arrives.
jsonl_complete_end() {
    local file="$1" start="$2" end="$3" last_byte partial_bytes
    if (( end <= start )); then
        printf '%s\n' "$start"
        return 0
    fi

    last_byte=$(od -An -t x1 -j "$((end - 1))" -N 1 -- "$file") || return 1
    if [[ "$last_byte" =~ ^[[:space:]]*0a$ ]]; then
        printf '%s\n' "$end"
    else
        partial_bytes=$(jsonl_read_range "$file" "$start" "$end" | tail -n 1 | wc -c) || return 1
        printf '%s\n' "$((end - partial_bytes))"
    fi
}
