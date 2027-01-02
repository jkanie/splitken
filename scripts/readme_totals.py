#!/usr/bin/env python3
"""Check what the README says of GET /v1/groups/{id}/totals against a running server.

  readme_totals.py BASE_URL          make a group with a 3-way dinner, check it, print the group id
  readme_totals.py BASE_URL GROUP    check the same group again, such as after a re-start
"""

import json
import sys
import urllib.request


def call(base, method, path, body=None):
    req = urllib.request.Request(
        base.rstrip("/") + path,
        data=json.dumps(body).encode() if body is not None else None,
        method=method,
        headers={"Content-Type": "application/json"},
    )
    with urllib.request.urlopen(req, timeout=30) as resp:
        return json.loads(resp.read())


def check(base, group):
    totals = call(base, "GET", f"/v1/groups/{group}/totals")
    members = totals["members"]
    paid = sum(m["paid"] for m in members)
    share = sum(m["share"] for m in members)
    print(f"spent {totals['spent']}, paid {paid}, share {share}, shares {[m['share'] for m in members]}")
    # The README: the paid values and the share values each add up to spent.
    if not (paid == share == totals["spent"] == 1000):
        sys.exit("the paid and the share values do not each add up to spent")
    # The equal split gives the left-over cent to the 1st participant.
    if [m["share"] for m in members] != [334, 333, 333]:
        sys.exit("a 10.00 dinner split 3 ways is not 3.34, 3.33, 3.33")


def main(base, group=None):
    if group is None:
        group = call(base, "POST", "/v1/groups", {"name": "Trip", "currency": "CAD", "members": ["Ana", "Ben", "Cy"]})["id"]
        expense = {
            "id": "e1",
            "description": "Dinner",
            "amountCents": 1000,
            "paidBy": "m1",
            "participants": ["m1", "m2", "m3"],
            "method": "equal",
        }
        op = {"opId": "op1", "clientId": "ci", "lamport": 1, "kind": "expense", "expense": expense}
        call(base, "POST", f"/v1/groups/{group}/sync", {"since": 0, "ops": [op]})
    check(base, group)
    print(group)


if __name__ == "__main__":
    if len(sys.argv) not in (2, 3):
        sys.exit(__doc__)
    main(*sys.argv[1:])
