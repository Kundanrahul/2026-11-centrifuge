# Centrifuge Vault Development Kit: Security Review

Independent security review of the Centrifuge Vault Development Kit (VDK), done as part of a Sherlock Audit Engine contest in November 2026.

| Protocol | Platform | Date | Language | nSLOC | Findings by severity | Official report |
|---|---|---|---|---:|---|---|
| [Centrifuge: Vault Development Kit](/report.md) | Sherlock (Audit Engine) | 2026-11 | Solidity | 2,690 | 0 Critical / 0 High / 1 Medium / 0 Low | TBD |

## About the protocol

Centrifuge tokenizes real-world assets. Each pool is managed on one hub chain, and investors enter and exit through vaults on spoke chains. The VDK is the vault layer on those spoke chains. It supports:

- **Async requests (ERC-7540):** deposits and redemptions are requested, settled by the pool, then claimed.
- **Instant trades (ERC-4626):** deposits and redemptions execute immediately at oracle prices.
- **Plugins chosen by each pool:** request policies, instant policies, oracles, liquidity routes and share-token hooks.

## What was reviewed

19 Solidity files (2,690 nSLOC), covering:

- vault accounting, request settlement and claims
- instant pricing, fees and capacity
- liquidity routes
- cross-chain request messages
- hub-side order management
- oracle validity checks
- share-token restrictions
- vault deployment

## Threat model

The threat model sets out what needs protecting, who could attack it and which assumptions the design relies on:

- **Assets:** vault funds, share tokens, pending requests, claimable balances and committed prices.
- **Actors:** investors, pool managers, keepers, governance, price updaters, cross-chain messengers and external protocols. Each has its powers, trust assumption, worst case and mitigations listed.
- **Trust boundaries:** between pools, between hub and spoke chains, and with external price sources, messaging and tokens.
- **Economic analysis:** attacker cost and profit against the victims' loss, with every assumption stated.
- **Operational risks:** upgrades, pausing, key management and stale prices.

## Invariants

An invariant is a property that must hold whatever users or attackers do. The review checked properties such as:

- Claims never exceed what was settled, and rounding favours the vault.
- Reserved funds are released only once.
- A request is tied to its own vault and cannot be settled through another.
- Instant trades use only prices that are set, fresh and not paused.
- Role checks run before state changes.
- One pool cannot move, lock or corrupt another pool's funds or state.

The repository includes a Foundry fuzz test for the property the reported issue breaks. It fails on the audited code and passes once the proposed fix is applied.

## How the finding is supported

- **Proof of concept:** four Foundry tests that reproduce the issue and measure its impact.
- **Property test:** one fuzz test with 64 runs per execution.
- **Proposed fix:** a patch checked against the proof of concept, the property test and 201 of the protocol's existing tests.

## Repository layout

| Path | Contents |
|---|---|
| `report.md` | Full report: scope, severity method, system overview, areas reviewed and trust risks |
| `threat-model.md` | Assets, actors, trust boundaries, economic analysis and operational risks |
| `findings/` | Finding write-up, proof of concept, property test and proposed fix |
| `foundry.toml` | Foundry configuration shared by all tests |
| `lib/` | Notes on the audited code, which is not included here |

The tests need the audited protocol code in `lib/centrifuge-protocol/`, so they don't run from a fresh clone.

## Disclaimer

This was a time-boxed review of specific files at one commit. It does not guarantee that the code is free of vulnerabilities.
