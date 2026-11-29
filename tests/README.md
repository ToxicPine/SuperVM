# Tests

Requires Python 3.12+. Run from the repository root:

```sh
python3 tests/e2e.py components
python3 tests/e2e.py store /path/to/snix
python3 tests/e2e.py guest --dax /path/to/crosvm /path/to/snix /path/to/fixture /new/evidence-directory
```

Success is silent; failures emit JSON on stderr. Add `--verbose` before the
subcommand for progress. See [validation](../docs/validation.md) for
prerequisites and additional checks, and [guest sealing](../docs/guest-seal.md)
for fixture setup.

## Standalone checks

`e2e.py` does not run these:

- `guest-kernel-patches.sh`: the kernel patches apply to the pinned source.
- `guest-kernel-objects.nix`, `native-seal.sh`: see
  [guest sealing](../docs/guest-seal.md).
- `native-guest-smoke.sh`: run inside a booted default example guest.
- `dax-hold-extent.py`, `dax-shared-backing.py`: check by hand that two guests
  share a file's pages.
- `*-test.sh`: self-tests of these helpers.
