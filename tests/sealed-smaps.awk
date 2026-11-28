# Check host VMA protections and successful KSM accounting for one VM.
# Set expected_writable_kib for a strict-subset seal fixture; defaults to zero.
# Optionally set expected_sealed_kib to check the exact protected footprint.
# Does not inspect KVM memslots or identify the peer sharing the pages.
/^[[:xdigit:]]+-[[:xdigit:]]+ / {
    if (private && !flags_seen) bad = 1
    private = ($NF == "[anon:crosvm_guest_private]")
    flags_seen = 0
    if (private) {
        regions++
        sealed = ($2 == "r--p")
        if (!sealed && $2 != "rw-p") bad = 1
    }
}
/^Size:/ {
    if (private) {
        if (sealed) sealed_kib += $2
        else writable_kib += $2
    }
}
/^KSM:/ {
    if (private) {
        if (sealed) merged += $2
        else if ($2 != 0) bad = 1
    }
}
/^VmFlags:/ {
    if (private) {
        flags_seen = 1
        eligible = 0
        for (i = 2; i <= NF; i++)
            if ($i == "mg") eligible = 1
        if (eligible != sealed) bad = 1
    }
}
END {
    if (private && !flags_seen) bad = 1
    printf "private boot VMAs=%d sealed=%d KiB writable=%d KiB KSM=%d KiB\n",
        regions, sealed_kib, writable_kib, merged
    if (!regions || !sealed_kib || bad || !merged ||
        writable_kib != expected_writable_kib + 0 ||
        (expected_sealed_kib != "" && sealed_kib != expected_sealed_kib)) exit 1
}
