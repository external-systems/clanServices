# Evidence

Probe reports, raw result lines and prototype patches. Facts only: the
contract is `specs/data-plane-contract.md`.

- One folder per probe round, named by its start date.
- `*.md`: the report of one area. `*.txt`: raw lines of one VM run
  (`FINDING`, `PROBE` and summary lines). `*.patch`: the prototype that
  produced them.
- The patches of `2026-11-29/` apply to main at `07b4427`.
- A report is written after every VM run, then committed and pushed.
  Nothing lives only on one machine.
