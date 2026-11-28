# Check host VMA protections and successful KSM accounting for one VM.
# Set expected_writable_kib for a strict-subset seal fixture; defaults to zero.
# Set phase=preseal and expected_writable_kib=N for the paused boot baseline.
# Set expect_ksm=0 for seal-only; defaults to 1.
# Optionally set expected_sealed_kib to check the exact protected footprint.
# Does not inspect KVM memslots or identify the peer sharing the pages.
BEGIN {
    if (phase == "") phase = "sealed"
    if (phase != "preseal" && phase != "sealed") bad = 1
    if (phase == "preseal" && expected_writable_kib !~ /^[1-9][0-9]*$/) bad = 1
    if (expect_ksm == "") expect_ksm = 1
    else if (expect_ksm !~ /^[01]$/) bad = 1
}
/^[[:xdigit:]]+-[[:xdigit:]]+ / {
    if (private && (!flags_seen || !size_seen || !ksm_seen)) bad = 1
    private = ($NF == "[anon:crosvm_guest_private]")
    flags_seen = size_seen = ksm_seen = 0
    if (private) {
        regions++
        sealed = ($2 == "r--p")
        if (!sealed && $2 != "rw-p") bad = 1
    }
}
/^Size:/ {
    if (private) {
        size_seen = 1
        if (sealed) sealed_kib += $2
        else writable_kib += $2
    }
}
/^KSM:/ {
    if (private) {
        ksm_seen = 1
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
        if (eligible != (sealed && expect_ksm)) bad = 1
    }
}
END {
    if (private && (!flags_seen || !size_seen || !ksm_seen)) bad = 1
    printf "private boot VMAs=%d sealed=%d KiB writable=%d KiB KSM=%d KiB\n",
        regions, sealed_kib, writable_kib, merged
    if (phase == "preseal") {
        if (!regions || bad || sealed_kib || merged ||
            writable_kib != expected_writable_kib + 0) exit 1
        exit 0
    }
    if (!regions || !sealed_kib || bad || (expect_ksm ? !merged : merged != 0) ||
        writable_kib != expected_writable_kib + 0 ||
        (expected_sealed_kib != "" && sealed_kib != expected_sealed_kib)) exit 1
}
