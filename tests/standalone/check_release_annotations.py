"""Read only tool descriptions; never run a tool, a service, or a package."""
import sys
from pathlib import Path

if __name__ == "__main__":
    directory = Path(__file__).resolve().parent
    sys.path.insert(0, str(directory))
    from package_preflight import probe_checkout
    issues = probe_checkout(directory.parents[1])
    for issue in issues:
        print(issue["code"] + ": " + issue["detail"], file=sys.stderr)
    raise SystemExit(1 if issues else 0)
