"""Compares the reports SyncCheck printed on two devices. Usage: check.py mac.log iphone.log"""

import json
import sys


def load(path):
    text = open(path, encoding="utf-8").read()
    # The last report in the log is the current one.
    return json.loads(text.rsplit("BEGIN REPORT", 1)[1].split("END REPORT", 1)[0])


def shared(lines):
    return sorted(line for line in lines if "KEEPHERE" not in line)


def main():
    mac, phone = (load(path) for path in sys.argv[1:3])
    both = (mac, phone)
    texts = [line.split(" ", 1)[1] for line in mac["entries"]]
    results = {
        "reports come from two devices": (mac["device"], phone["device"]) == ("mac", "iphone"),
        "one iCloud account": mac["account"] == phone["account"],
        "both are up to date": all(report["status"] == "upToDate" for report in both),
        "same memories": shared(mac["entries"]) == shared(phone["entries"]),
        "same facts": shared(mac["facts"]) == shared(phone["facts"]),
        # Of 40 memories, one was corrected twice (+1), two were forgotten, two were saved offline.
        "nothing lost": len(shared(mac["entries"])) == 41 and len(shared(mac["facts"])) == 2,
        "both offline corrections are there": all(
            f"mac memory 2 corrected on {device}" in texts for device in ("mac", "iphone")
        )
        and "mac memory 2" not in texts,
        "both offline saves are there": all(
            f"{device} memory saved offline" in texts for device in ("mac", "iphone")
        ),
        "nothing forgotten came back": not {"mac memory 3", "iphone memory 3"} & set(texts),
        "each device still has its private note": all(
            f"KEEPHERE {report['device']} private note" in " ".join(report["entries"])
            and len(report["keptIDs"]) == 3
            for report in both
        ),
        "private notes are on one device only": all(
            f"KEEPHERE {other['device']}" not in " ".join(report["entries"] + report["facts"])
            for report, other in ((mac, phone), (phone, mac))
        ),
        "iCloud was read, and its text is searchable": all(
            len(report["cloudRecordNames"]) > 40 and report["cloudRecordsWithOrdinaryText"] >= 41
            for report in both
        ),
        "no private text in iCloud": not any(report["cloudRecordsWithSecrets"] for report in both),
        "no private ID in iCloud": not any(
            kept in name
            for report in both
            for name in report["cloudRecordNames"]
            for kept in mac["keptIDs"] + phone["keptIDs"]
        ),
    }
    for name, passed in results.items():
        print("PASS" if passed else "FAIL", name)
    return 0 if all(results.values()) else 1


if __name__ == "__main__":
    sys.exit(main())
