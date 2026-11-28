# Check host VMA protections and successful KSM accounting for one VM.
# Does not inspect KVM memslots or identify the peer sharing the pages.
/^[[:xdigit:]]+-[[:xdigit:]]+ / {
    selected = ($NF == "[anon:crosvm_guest_private]")
    if (selected) {
        regions++
        if ($2 != "r--p") bad = 1
    }
}
/^KSM:/ {
    if (selected) merged += $2
}
/^VmFlags:/ {
    if (selected) {
        eligible = 0
        for (i = 2; i <= NF; i++)
            if ($i == "mg") eligible = 1
        if (eligible) eligible_regions++
    }
}
END {
    printf "private boot VMAs=%d mergeable=%d KSM=%d KiB\n", regions, eligible_regions, merged
    if (!regions || bad || eligible_regions != regions || !merged) exit 1
}
