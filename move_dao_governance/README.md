# MoveDaoGovernance 🏛️

Token-weighted on-chain DAO governance protocol in Move for Aptos.

## Features
- 🪙 Stake APT to earn voting power (1 octa = 1 vote weight)
- 📜 Submit proposals (requires ≥ 10 APT staked)
- 🗳️ Vote FOR / AGAINST within a 3-day window
- ⏳ Successful proposals enter a 1-day time-lock before execution
- 🔢 Quorum enforcement: 10% of total staked must participate
- ✅ Full proposal lifecycle: Active → Queued → Executed (or Rejected)

## DAO Parameters

| Parameter           | Value    |
|---------------------|----------|
| Min Proposal Stake  | 10 APT   |
| Voting Period       | 3 days   |
| Time-lock Delay     | 1 day    |
| Quorum              | 10% of staked supply |

## Proposal Lifecycle

```
stake()
  └─► submit_proposal()
        └─► vote() × N   (within voting window)
              └─► queue_proposal()   (after deadline, if quorum + majority met)
                    └─► execute_proposal()  (after time-lock)
```

## State Transitions

```
ACTIVE (0) ──► QUEUED (1) ──► EXECUTED (2)
           └─► REJECTED (3)
```

## View Functions

```bash
# Member's current voting power
aptos move view --function-id <addr>::dao_governance::voting_power \
  --args address:<member>

# Vote tallies for proposal #0
aptos move view --function-id <addr>::dao_governance::proposal_votes \
  --args address:<dao> u64:0

# Proposal state (0=Active, 1=Queued, 2=Executed, 3=Rejected)
aptos move view --function-id <addr>::dao_governance::proposal_state \
  --args address:<dao> u64:0
```

## Quick Start

```bash
aptos move compile
aptos move test
aptos move publish
```
