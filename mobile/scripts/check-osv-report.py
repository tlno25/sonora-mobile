"""Gate OSV findings without discarding the original report.

Two known transitive maintenance notices are temporarily non-blocking.
Any security finding, changed advisory, expired exception, or scanner
failure remains blocking. Review by 2027-03-13.
"""
import datetime
import json
import sys

MAINTENANCE_NOTICES = {
    ("basic-toml", "0.1.10", "RUSTSEC-2026-0374"),
    ("paste", "1.0.15", "RUSTSEC-2024-0436"),
}
REVIEW_BY = datetime.date(2027, 3, 13)


def validate(report, status, today):
    if status not in (0, 1):
        raise ValueError(f"OSV scanner failed with exit {status}")
    findings = []
    for result in report["results"]:
        for entry in result["packages"]:
            package = entry["package"]
            for advisory in entry.get("vulnerabilities", []):
                key = (package["name"], package["version"], advisory["id"])
                affected = advisory.get("affected", [])
                informational = (
                    bool(affected)
                    and all(a.get("database_specific", {}).get("informational") == "unmaintained"
                            and not a.get("database_specific", {}).get("cvss")
                            and not a.get("severity")
                            for a in affected)
                    and not advisory.get("severity")
                    and all(not group.get("max_severity") for group in entry.get("groups", []))
                    and not advisory.get("aliases")
                    and package.get("ecosystem") == "crates.io"
                )
                if key not in MAINTENANCE_NOTICES or not informational or today >= REVIEW_BY:
                    raise ValueError(f"Blocking advisory: {key}")
                findings.append(key)
    if status == 1 and not findings:
        raise ValueError("Scanner reported findings but no reviewed notices were found")
    if status == 0 and findings:
        raise ValueError("Unexpected scanner status for reported findings")
    return findings


if __name__ == "__main__":
    path, status = sys.argv[1:]
    try:
        with open(path, encoding="utf-8") as source:
            notices = validate(json.load(source), int(status),
                               datetime.datetime.now(datetime.timezone.utc).date())
        for name, version, advisory in notices:
            print(f"::warning::{name} {version}: {advisory} is a maintenance notice; review before {REVIEW_BY}")
        print("No blocking findings in the OSV report.")
    except (ValueError, KeyError, TypeError, OSError) as exc:
        sys.exit(str(exc))
