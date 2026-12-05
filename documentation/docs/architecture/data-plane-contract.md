# Data plane contract

The services make promises about packets, guards and network changes.
Each promise is one clause with a stable id. The full list is
`specs/data-plane-contract.md` in the repository. This page explains
how to read it.

## What a clause says

| Part | Meaning |
| --- | --- |
| Id | `DP-` plus an area letter and a number. Never reused. |
| Promise | What an actor can and cannot do. |
| Owner | The service that keeps the promise. |
| Mechanism | How the design keeps it. This may change. The promise may not. |
| Today | `proven`, `built`, `planned` or `broken`. |
| Proof | The VM suite verdict or the check that proves it. |

## The areas

| Letter | Area | Example promise |
| --- | --- | --- |
| S | Sender truth | A packet from outside the fabric cannot claim a fabric or pod address. |
| F | Fabric | A fabric address never leaves by a link outside the fabric. |
| K | Kubernetes | A pod refuses the outside unless it is labelled. The guards come back when deleted. |
| G | Routers and translators | Only declared clients use the NAT64 translator. |
| N | Host networking | A change that breaks the deploy link is rolled back. |
| H | Forwarding hosts | A machine whose guard is gone closes within seconds. |
| B | Remote builder | One client cannot change what another client receives. A key speaks the store protocol and nothing else. |
| E | Evaluation | A fleet whose machines disagree does not evaluate. |
| T | Test honesty | A clause without a proof fails the check. |

## Where it stands

The contract was written from a review of the whole repository on
2026-11-29, with six rounds of probes on virtual machines. Part 2
(`specs/part2-plan.md`) built it: the shared guards, the fabric and
netif fixes, the router and translator fixes, the Kubernetes guards and
admission rules, and five things that did not exist before:

| New | What it is | Page |
| --- | --- | --- |
| `edge` | Public addresses for a cluster, spread over every node with a ready backend | [edge](../services/edge.md) |
| `floating-ip` | Moves a provider's floating address to a healthy border | [floating-ip](../services/floating-ip.md) |
| Host services | A typed export for a service on a machine: who scrapes, what pods may reach | `specs/host-services.md` |
| `monitoring` | Prometheus, Alertmanager and Grafana on a fabric member | [monitoring](../services/monitoring.md) |
| `remote-builder` | Rebuilt: an own sshd per instance, untrusted by default | [remote-builder](../services/remote-builder.md) |

Each clause's row says `proven` (a suite on the service's own code),
`built` (code and eval tests, no boot yet) or `planned`, and names its
proof. The contract also lists what is deliberately not promised (its
"stated limits"), so nobody has to guess.

## Rules for proofs

- A "cannot" proof needs a control: the same path must work for the
  actor that is allowed. "Nothing arrived" alone proves nothing.
- A proof on a test fixture is not a proof of a service.
- A static check will fail when a clause has no proof, or when a test
  verdict belongs to no clause.
