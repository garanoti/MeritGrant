# MeritGrant

MeritGrant is a Stacks blockchain smart contract that manages merit-based selection rounds for scholarships, fellowships, and student financial-aid disbursements. It provides a fully on-chain workflow: a funding pool is deposited at round creation, applicants submit statements, authorized reviewers score submissions, and after the deadline the contract owner finalizes results by ranking applicants and marking the top N as winners who may then claim their STX awards directly.

---

## Table of Contents

- [Features](#features)
- [How It Works](#how-it-works)
- [Contract Reference](#contract-reference)
  - [Constants](#constants)
  - [Public Functions](#public-functions)
  - [Read-Only Functions](#read-only-functions)
  - [Error Codes](#error-codes)
- [Installation](#installation)
- [Running Tests](#running-tests)
- [Deployment](#deployment)
- [Security Considerations](#security-considerations)
- [License](#license)

---

## Features

- **Permissioned round creation** — Only the contract owner can open a grant round, set the funding pool, maximum awards, per-winner payout, and application deadline.
- **Reviewer access control** — The owner authorizes up to 20 reviewers per round. Reviewers can be added or removed while the round is open.
- **One application per address** — Each principal may submit exactly one application per round, with a personal statement of up to 256 characters.
- **Tamper-resistant scoring** — Scores are integers in [0, 100]. Each reviewer may score a given applicant only once. The contract accumulates a running total and review count, computing averages on demand.
- **Automated winner selection** — Finalization runs a two-pass fold over all applicants: pass one determines the minimum average score required to enter the top N; pass two marks qualifying applicants as winners. Ties at the boundary are resolved by application order (earlier index wins).
- **Individual STX disbursement** — Each winner independently calls `claim-award` to receive their micro-STX payout. Claims are marked before transfer to prevent re-entrancy.
- **Unspent pool reclaim** — After finalization the owner can recover any STX not allocated to winners (e.g., when fewer applicants existed than max awards).
- **Fully on-chain enumeration** — Applicant and reviewer lists are stored as indexed maps so off-chain clients can iterate without maintaining separate state.

---

## How It Works

```
Owner                Applicant            Reviewer             Winner
  |                     |                    |                    |
  |-- create-round -->  |                    |                    |
  |-- add-reviewer -->  |                    |                    |
  |                     |-- apply ---------> |                    |
  |                     |                    |-- score-app -----> |
  |                     |     (deadline passes)                   |
  |-- finalize-round -> |                    |                    |
  |                     |                    |                 claim-award
  |-- reclaim-unspent   |                    |                    |
```

1. The contract owner calls `create-round`, depositing the full funding pool from their wallet into the contract.
2. The owner calls `add-reviewer` one or more times to authorize scorers.
3. Applicants call `apply` with a personal statement before the deadline block.
4. Authorized reviewers call `score-application` for each applicant they evaluate.
5. After `stacks-block-height` exceeds `deadline-block`, the owner calls `finalize-round`. The contract ranks applicants by average score and marks the top N as winners.
6. Winners call `claim-award` to pull their STX payout.
7. The owner may call `reclaim-unspent` to recover any remaining pool balance.

---

## Contract Reference

### Constants

| Name | Value | Description |
|---|---|---|
| `MAX-RAW-SCORE` | `u100` | Maximum score a reviewer may assign |
| `MAX-REVIEWERS` | `u20` | Maximum authorized reviewers per round |
| `MAX-APPLICANTS` | `u200` | Maximum applicants tracked per round |

---

### Public Functions

#### `create-round`

Creates a new grant round and transfers the funding pool from the owner's wallet into the contract.

**Access:** Contract owner only.

| Parameter | Type | Description |
|---|---|---|
| `name` | `(string-ascii 64)` | Human-readable label for the round |
| `grant-type` | `(string-ascii 32)` | Category string, e.g. `"scholarship"`, `"fellowship"`, `"aid"` |
| `pool-ustx` | `uint` | Total micro-STX deposited to fund awards |
| `award-per-winner` | `uint` | Micro-STX paid to each winner |
| `max-awards` | `uint` | Maximum number of winners to select |
| `max-score` | `uint` | Display ceiling for average scores |
| `deadline-block` | `uint` | Stacks block height after which applications close |

**Returns:** `(ok uint)` — the new round ID.

**Validation:**
- All numeric parameters must be greater than zero.
- `deadline-block` must be in the future.
- `pool-ustx` must be at least `award-per-winner * max-awards`.

---

#### `add-reviewer`

Authorizes a principal to score applications in the specified round.

**Access:** Contract owner only.

| Parameter | Type | Description |
|---|---|---|
| `round-id` | `uint` | Target round |
| `reviewer` | `principal` | Address to authorize |

**Returns:** `(ok true)`

**Notes:** The round must be open (not finalized and before its deadline). A round may have at most 20 reviewers.

---

#### `remove-reviewer`

Revokes a reviewer's authorization. Previously submitted scores are not affected.

**Access:** Contract owner only.

| Parameter | Type | Description |
|---|---|---|
| `round-id` | `uint` | Target round |
| `reviewer` | `principal` | Address to deauthorize |

**Returns:** `(ok true)`

---

#### `apply`

Submits an application to an open round. Each address may apply at most once per round.

**Access:** Any principal.

| Parameter | Type | Description |
|---|---|---|
| `round-id` | `uint` | Target round |
| `statement` | `(string-ascii 256)` | Personal statement or application narrative |

**Returns:** `(ok true)`

**Notes:** The round must be open. The total number of applicants per round is capped at 200.

---

#### `score-application`

Records a reviewer's score for a specific applicant. Scores are integers in [0, 100]. Each reviewer may score a given applicant only once.

**Access:** Authorized reviewers only.

| Parameter | Type | Description |
|---|---|---|
| `round-id` | `uint` | Target round |
| `applicant` | `principal` | Address of the applicant to score |
| `score` | `uint` | Integer score in the range [0, 100] |

**Returns:** `(ok true)`

**Notes:** The round must still be open at the time of scoring.

---

#### `finalize-round`

Closes the round, ranks all applicants by average score, and marks the top N as winners. Returns the actual number of winners selected.

**Access:** Contract owner only.

| Parameter | Type | Description |
|---|---|---|
| `round-id` | `uint` | Round to finalize |

**Returns:** `(ok uint)` — actual number of winners marked.

**Algorithm:**
- **Pass 1** iterates all applicant indices to determine the minimum average score that falls within the top N slots.
- **Pass 2** iterates again, marking applicants whose average score meets or exceeds the threshold as winners (up to max-awards). Ties at the boundary are broken by application index: earlier applicants are preferred.

**Notes:** `stacks-block-height` must exceed `deadline-block`. A round may only be finalized once.

---

#### `claim-award`

Transfers the winner's STX payout from the contract to the caller.

**Access:** Any principal who is marked as a winner and has not yet claimed.

| Parameter | Type | Description |
|---|---|---|
| `round-id` | `uint` | Round in which the caller won |

**Returns:** `(ok uint)` — micro-STX amount transferred.

**Notes:** The claimed flag is set before the transfer executes to prevent re-entrancy.

---

#### `reclaim-unspent`

Returns any STX remaining in the round's pool (not allocated to winners) to the contract owner. Can only be called once per round.

**Access:** Contract owner only.

| Parameter | Type | Description |
|---|---|---|
| `round-id` | `uint` | Finalized round from which to reclaim |

**Returns:** `(ok uint)` — micro-STX amount returned to the owner.

**Notes:** The round must be finalized. The stored `pool-ustx` value is reduced to the total awarded amount to prevent a second reclaim.

---

### Read-Only Functions

| Function | Parameters | Returns | Description |
|---|---|---|---|
| `get-round` | `round-id: uint` | `(optional {...})` | Full round metadata record |
| `get-application` | `round-id: uint`, `applicant: principal` | `(optional {...})` | Application record including score totals, winner flag, and claimed flag |
| `get-average-score` | `round-id: uint`, `applicant: principal` | `(ok uint)` | Computed average score; `u0` if no reviews submitted |
| `has-reviewed` | `round-id: uint`, `applicant: principal`, `reviewer: principal` | `bool` | Whether the reviewer has already scored that applicant |
| `get-applicant-count-for-round` | `round-id: uint` | `uint` | Total number of applications submitted |
| `get-applicant-at-index` | `round-id: uint`, `index: uint` | `(optional {...})` | Applicant principal at the given index |
| `get-reviewer-count-for-round` | `round-id: uint` | `uint` | Number of reviewers authorized for the round |
| `is-reviewer` | `round-id: uint`, `reviewer: principal` | `bool` | Whether the principal is an active reviewer |
| `get-next-round-id` | none | `uint` | Next round ID to be assigned (equals total rounds created plus one) |

---

### Error Codes

| Code | Constant | Trigger Condition |
|---|---|---|
| `u100` | `ERR-NOT-OWNER` | Caller is not the contract owner |
| `u101` | `ERR-NOT-REVIEWER` | Caller is not an authorized reviewer |
| `u102` | `ERR-ROUND-NOT-FOUND` | No round exists for the given ID |
| `u103` | `ERR-ROUND-CLOSED` | Round deadline has passed or round is finalized |
| `u104` | `ERR-ROUND-STILL-OPEN` | Action requires the round to be past its deadline |
| `u105` | `ERR-ROUND-FINALIZED` | Round has already been finalized |
| `u106` | `ERR-ROUND-NOT-FINALIZED` | Action requires a finalized round |
| `u107` | `ERR-ALREADY-APPLIED` | Caller has already submitted an application to this round |
| `u108` | `ERR-APP-NOT-FOUND` | No application found for the given round and applicant |
| `u109` | `ERR-ALREADY-SCORED` | Reviewer has already scored this applicant in this round |
| `u110` | `ERR-INVALID-SCORE` | Score exceeds `MAX-RAW-SCORE` (100) |
| `u111` | `ERR-NOT-A-WINNER` | Caller was not selected as a winner |
| `u112` | `ERR-ALREADY-CLAIMED` | Winner has already claimed their award |
| `u113` | `ERR-INSUFFICIENT-FUNDS` | Pool does not cover declared awards, or no unspent balance to reclaim |
| `u114` | `ERR-INVALID-PARAMS` | One or more parameters fail validation checks |
| `u115` | `ERR-TRANSFER-FAILED` | STX transfer failed |
| `u116` | `ERR-MAX-REVIEWERS` | Round already has 20 reviewers |
| `u117` | `ERR-ALREADY-REVIEWER` | Principal is already an authorized reviewer |
| `u118` | `ERR-REVIEWER-NOT-FOUND` | Principal is not a reviewer in the round |

---

## Installation

### Prerequisites

- [Clarinet](https://github.com/hirosystems/clarinet) v2.0 or later
- [Node.js](https://nodejs.org) v18 or later (for test scripts, optional)
- A funded Stacks wallet for mainnet or testnet deployment

### Install Clarinet

**macOS (Homebrew)**

```bash
brew install clarinet
```

**Linux / Windows (via cargo)**

```bash
cargo install clarinet
```

Verify the installation:

```bash
clarinet --version
```

### Clone and Set Up the Project

```bash
git clone https://github.com/your-org/merit-grant.git
cd merit-grant
clarinet check
```

`clarinet check` type-checks the contract and reports any syntax or type errors.

---

## Running Tests

Unit tests live in the `tests/` directory and use the Clarinet SDK with Vitest.

```bash
clarinet test
```

To run a specific test file:

```bash
clarinet test tests/merit-grant_test.ts
```

To open the interactive Clarinet console for manual testing:

```bash
clarinet console
```

Inside the console you can call functions directly:

```clarinet
(contract-call? .merit-grant create-round "Spring 2026" "scholarship" u10000000 u1000000 u5 u100 u200)
```

---

## Deployment

### Testnet

1. Configure your deployer account in `settings/Testnet.toml` with a funded testnet address and private key.

2. Deploy using the Clarinet deployment plan:

```bash
clarinet deployments generate --testnet
clarinet deployments apply --testnet
```

3. Confirm the deployment by looking up the contract on the [Stacks Explorer](https://explorer.stacks.co/?chain=testnet).

### Mainnet

1. Ensure your deployer wallet holds enough STX to cover:
   - Contract deployment fees
   - The funding pool for each round you intend to create

2. Configure `settings/Mainnet.toml` with your mainnet deployer address and private key.

3. Generate and review the deployment plan:

```bash
clarinet deployments generate --mainnet
```

4. Apply the deployment:

```bash
clarinet deployments apply --mainnet
```

5. After deployment, record the fully qualified contract identifier in the format `SP<deployer-address>.merit-grant` and use it in all subsequent contract-call transactions.

### Post-Deployment Checklist

- Call `create-round` to open the first grant round and deposit the funding pool.
- Call `add-reviewer` for each authorized reviewer address before the application window closes.
- Monitor the deadline block height using the Stacks Explorer or a Stacks node RPC endpoint (`/v2/info`).
- After the deadline block is reached, call `finalize-round`.
- Notify winners so they can call `claim-award`.
- Call `reclaim-unspent` if the winner count is lower than `max-awards`.

---

## Security Considerations

- **Contract owner is set at deploy time** to `tx-sender` and is immutable. Deploy from the address that will administer all grant rounds.
- **Re-entrancy guard** — `claim-award` marks the application as claimed before executing the STX transfer.
- **Double-reclaim prevention** — `reclaim-unspent` reduces the stored pool balance to the total awarded amount so it cannot be called twice for the same round.
- **Score manipulation** — reviewers are added by the owner and each reviewer may score a given applicant only once, preventing score inflation through duplicate submissions.
- **Pool adequacy** — `create-round` enforces that `pool-ustx >= award-per-winner * max-awards` at the time of creation, ensuring the contract always holds enough STX to pay all declared awards.
- **Finalization is irreversible** — once `finalize-round` succeeds, the winner set is permanent. Verify reviewer scores and applicant counts before calling finalize.

---

## License

This project is released under the MIT License. See `LICENSE` for details.