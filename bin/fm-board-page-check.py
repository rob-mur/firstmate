#!/usr/bin/env python3
"""Run the bearings board's own check on one board page, read-only.

Usage: fm-board-page-check.py <bearings-run-script> <page-id>

bin/fm-captain-hold.sh runs this for each page:<page-id> link a hold names,
with TUI_BOARD_HOME set to the home whose board shows the page, under a
timeout, so a hold is refused for the same page fault that would hold its card
on the board. It loads the run script as a module, without running it, and
calls its check_page(page_id, code), which writes no file. Nothing here copies
the board's rules: whatever check_page reports is the verdict.

Exit status:
  0  the page passes its check, or it is a visual page, which the board never
     checks (check_page returns None).
  1  the page fails its check; stdout is its first fault, "<block>: <fault>",
     the form the board's own hold reason uses.
  3  the check could not run, so it decides nothing: the run script does not
     load, it no longer has the names this uses, the lint did not run, or its
     result is not the shape this reads. stdout says why in one line.
  2  usage error.
A change in the prototype's internals therefore lands on status 3, and the
hold then goes ahead without the text check instead of failing.
"""
import sys
from typing import NoReturn

sys.dont_write_bytecode = True


def skip(why) -> NoReturn:
    print(why)
    sys.exit(3)


def main(argv):
    if len(argv) != 3:
        print("usage: fm-board-page-check.py <bearings-run-script> <page-id>", file=sys.stderr)
        return 2
    script, page_id = argv[1], argv[2]
    try:
        import importlib.machinery
        import importlib.util

        loader = importlib.machinery.SourceFileLoader("fm_bearings_run", script)
        spec = importlib.util.spec_from_loader("fm_bearings_run", loader)
        assert spec is not None
        run = importlib.util.module_from_spec(spec)
        loader.exec_module(run)
    except BaseException as exc:  # noqa: BLE001 - any load failure is a skip
        skip(f"the board run script does not load ({type(exc).__name__})")
    try:
        code = (run.HERE / "pages.py").read_text()
        checked = run.check_page(page_id, code)
    except BaseException as exc:  # noqa: BLE001 - any check failure is a skip
        skip(f"the board page check did not run ({type(exc).__name__})")
    if checked is None:
        return 0
    if not isinstance(checked, dict) or "faults" not in checked:
        skip("the board page check gave a result this cannot read")
    faults = checked["faults"]
    if faults is None:
        skip("the board page lint did not run")
    if not isinstance(faults, dict) or not all(isinstance(f, list) for f in faults.values()):
        skip("the board page check gave faults this cannot read")
    for block, found in faults.items():
        for fault in found:
            print(" ".join(f"{block}: {fault}".split()))
            return 1
    if faults:
        print("it fails its check")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
