"""checks.contract (DP-T1): read the contract, the suite files and
tests/contract.nix (as JSON) against each other. Nothing boots.

Fails when:
  - a clause has no proof and is not withdrawn;
  - a clause has no status word, or a `proven` clause names no proof
    that exists (a registered suite, a check, nix-unit);
  - a suite file's verdict, control or fact id is mapped to no clause,
    or to a clause or decision row that does not exist;
  - the map names an id the file no longer has;
  - a verdict id has no control and is not listed as owing one, or is
    listed and has one;
  - a proof cell cites a verdict id (`K05`, `HT30`, `E01 to E03`) that no
    suite file maps to that clause, or a `proven` clause has no mapped
    verdict and names no check, nix-unit test or `*_OK` marker;
  - a proof cell cites a `*_OK` marker that no suite file prints;
  - a clause with a `proven` part names a suite in its proof cell and
    cites no verdict id and no marker (a phrase is no citation);
  - a Today cell says a part waits for a run (a status is a word; the run
    is the evidence, and a row that waits is stale after the run).
"""

import argparse
import json
import pathlib
import re
import sys

STATUS = ["proven", "built", "planned", "broken", "fix-held", "withdrawn"]
ID = re.compile(r"^([A-Z]+)([0-9]+)([a-z0-9]*)$")
# a verdict id cited in a proof cell: one to three capitals, two or three
# digits, an optional variant ("K05", "HT30", "K11f"); not part of a clause
# id (DP-K22) or a file name. A full stop that ends a sentence is no
# file name: "F30." cites F30.
CITED = re.compile(r"(?<![-/.\w])([A-Z]{1,3}[0-9]{2,3})[a-z]?(?![\w-]|\.\w)")
# a suite marker cited in a proof cell
MARKER = re.compile(r"(?<![\w])([A-Z][A-Z0-9_]*_OK)(?!\w)")
# a Today cell that leaves its status to a later run
WAITS = re.compile(r"\bwaits? for (the |a )?(full |next )?(VM )?(run|boot)", re.I)
CALL = re.compile(r"\b(verdict|control|fact)\(\s*f?\"([^\"]*)\"")
SPEC_OF = {"D": "specs/decisions.md", "N": "specs/netif.md", "G": "specs/gateway.md"}


def key_ids(key, where, problems):
    """The ids a key starts with, without variants (tests/suite-lib.nix)."""
    token = key.split()[0] if key.split() else ""
    ids = set()
    for part in token.split("/"):
        ends = re.split(r"\.\.|-", part)
        first = ID.match(ends[0])
        last = ID.match(ends[1]) if len(ends) == 2 else None
        if not first or len(ends) > 2 or (len(ends) == 2 and (not last or last.group(1) != first.group(1))):
            problems.append(f"{where}: key {key[:50]!r} does not start with an id")
            return set()
        if not last:
            ids.add(first.group(1) + first.group(2))
            continue
        width = len(first.group(2))
        for number in range(int(first.group(2)), int(last.group(2)) + 1):
            ids.add(first.group(1) + str(number).zfill(width))
    return ids


def clauses_of(text):
    """Contract rows: id -> (status cell, proof cell)."""
    rows = {}
    for line in text.splitlines():
        if not re.match(r"^\| (DP-[A-Z]+[0-9]+) \|", line):
            continue
        cells = [cell.strip() for cell in line.strip().strip("|").split("|")]
        rows[cells[0]] = (cells[-2], cells[-1])
    return rows


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--root", required=True)
    parser.add_argument("--map", required=True, help="tests/contract.nix as JSON")
    parser.add_argument("--suites", required=True, help="JSON list of registered suite names")
    args = parser.parse_args()
    root = pathlib.Path(args.root)
    contract_map = json.loads(pathlib.Path(args.map).read_text())
    suites = set(json.loads(pathlib.Path(args.suites).read_text()))
    problems = []

    clauses = clauses_of((root / "specs/data-plane-contract.md").read_text())
    if not clauses:
        problems.append("specs/data-plane-contract.md: no clause row found")
    counts = {}
    for clause, (status, proof) in sorted(clauses.items()):
        words = [word for word in re.findall(r"`([a-z-]+)`", status) if word in STATUS]
        if not words:
            problems.append(f"{clause}: no status word in its Today cell ({', '.join(STATUS)})")
            continue
        if "withdrawn" in words:
            counts["withdrawn"] = counts.get("withdrawn", 0) + 1
            continue
        if not proof or proof.lower() in ("none", "-", "—"):
            problems.append(f"{clause}: no proof and no stated limit")
        # a clause is proven only when nothing in its cell says otherwise
        state = "proven" if set(words) == {"proven"} else next(word for word in ["broken", "planned", "built", "proven"] if word in words)
        counts[state] = counts.get(state, 0) + 1
        if state != "proven":
            continue
        named = re.findall(r"`([^`]+)`", proof)
        exists = False
        for name in named:
            expanded = [name.replace("<distro>", distro) for distro in ("k3s", "rke2")] if "<distro>" in name else [name]
            if all(one in suites for one in expanded):
                exists = True
            elif "<distro>" in name or re.match(r"^(k3s|rke2|netif|router|hostile|nat-gateway|routed-fabric|remote-builder|floating-ip|monitoring)[a-z0-9-]*$", name):
                missing = [one for one in expanded if one not in suites]
                problems.append(f"{clause}: `proven` by suite {name}, which is not registered: {missing}")
        if not exists and not re.search(r"nix-unit|checks\.|`check", proof) and not re.search(r"\bCI\b|self-test", proof):
            problems.append(f"{clause}: `proven`, and its proof names no registered suite and no check")

    def target_exists(target):
        if target.startswith("DP-"):
            if target not in clauses:
                return f"{target} is no clause of the contract"
            if "`withdrawn`" in clauses[target][0]:
                return f"{target} is withdrawn"
            return None
        spec = SPEC_OF.get(target[0])
        if not spec or not re.match(r"^[DNG][0-9]+$", target):
            return f"{target} is no clause (DP-…) and no decision row (D…, N…, G…)"
        if not re.search(rf"^\| {target} \|", (root / spec).read_text(), re.M):
            return f"{target} is no row of {spec}"
        return None

    verdict_map = contract_map.get("verdicts", {})
    pending = contract_map.get("pendingControls", {})
    files = sorted(
        str(path.relative_to(root))
        for pattern in ("services/*/tests/vm/*.nix", "lib/*/tests/vm/*.nix", "tests/*.nix")
        for path in root.glob(pattern)
        # suite-kernel.nix is the kernel's self-test: its ids are dishonest on purpose
        if path.name not in ("suite-lib.nix", "contract.nix", "suite-kernel.nix")
    )
    seen_files = set()
    total = 0
    for name in files:
        text = (root / name).read_text()
        used = {"verdict": set(), "control": set(), "fact": set()}
        for kind, key in CALL.findall(text):
            used[kind] |= key_ids(key, name, problems)
        every = used["verdict"] | used["control"] | used["fact"]
        if not every:
            continue
        seen_files.add(name)
        total += len(used["verdict"])
        mapped = {}
        for target, ids in verdict_map.get(name, {}).items():
            why = target_exists(target)
            if why:
                problems.append(f"tests/contract.nix: {name}: {why}")
            for one in ids:
                if one in mapped:
                    problems.append(f"tests/contract.nix: {name}: id {one} belongs to two clauses ({mapped[one]}, {target})")
                mapped[one] = target
        unmapped = sorted(every - set(mapped))
        if unmapped:
            problems.append(f"{name}: id(s) that no clause names (add them to tests/contract.nix): {unmapped}")
        stale = sorted(set(mapped) - every)
        if stale:
            problems.append(f"tests/contract.nix: {name}: id(s) the file no longer has: {stale}")
        bare = sorted(used["verdict"] - used["control"])
        owed = sorted(pending.get(name, []))
        if bare != owed:
            problems.append(
                f"{name}: verdict id(s) without a positive control are {bare}; tests/contract.nix pendingControls lists {owed}. "
                "Give a new verdict its control (or make a positive proof a `fact`); remove an id that has its control now."
            )
        if "hostile_finish(" not in text:
            problems.append(f"{name}: collects verdicts and never calls hostile_finish()")
    # what each clause's ids are, over every suite file
    ids_of = {}
    for name, targets in verdict_map.items():
        for target, ids in targets.items():
            ids_of.setdefault(target, set()).update(ids)
    printed = "\n".join(
        (root / name).read_text()
        for pattern in ("services/*/tests/vm/*.nix", "lib/*/tests/vm/*.nix", "tests/*.nix")
        for name in [str(path.relative_to(root)) for path in root.glob(pattern)]
        if pathlib.Path(name).name not in ("suite-lib.nix", "contract.nix")
    )
    for clause, (status, proof) in sorted(clauses.items()):
        if WAITS.search(status):
            problems.append(f"{clause}: its Today cell waits for a run ({WAITS.search(status).group(0)!r}): give the status the run gave")
        if "`withdrawn`" in status:
            continue
        markers = set(MARKER.findall(proof))
        unprinted = sorted(one for one in markers if one not in printed)
        if unprinted:
            problems.append(f"{clause}: its proof cites marker(s) that no suite file prints: {unprinted}")
        suites_named = [
            name
            for name in re.findall(r"`([^`]+)`", proof)
            if name in suites or ("<distro>" in name and all(name.replace("<distro>", d) in suites for d in ("k3s", "rke2")))
        ]
        if "`proven`" in status and suites_named and not CITED.search(proof) and not markers:
            problems.append(f"{clause}: its proof names suite(s) {suites_named} and cites no verdict id and no *_OK marker")
        cited = set(CITED.findall(proof))
        wrong = sorted(one for one in cited if one not in ids_of.get(clause, set()))
        if wrong:
            problems.append(f"{clause}: its proof cites verdict id(s) that no suite file maps to it in tests/contract.nix: {wrong}")
        words = re.findall(r"`([a-z-]+)`", status)
        if set(w for w in words if w in STATUS) == {"proven"} and not ids_of.get(clause) and not re.search(r"nix-unit|checks\.|`check|_OK`|\bCI\b|self-test|`suite-kernel`", proof):
            problems.append(f"{clause}: `proven`, and no suite verdict is mapped to it and its proof names no check, nix-unit test or *_OK marker")
    for name in sorted((set(verdict_map) | set(pending)) - seen_files):
        problems.append(f"tests/contract.nix: {name} has no verdict (or does not exist)")

    owed_total = sum(len(ids) for ids in pending.values())
    print(f"contract: {len(clauses)} clauses: " + ", ".join(f"{count} {state}" for state, count in sorted(counts.items())))
    print(f"contract: {total} verdict ids in {len(seen_files)} suite files, {owed_total} control(s) still owed")
    if problems:
        print(f"contract: {len(problems)} problem(s):", file=sys.stderr)
        for problem in problems:
            print(f"  - {problem}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
