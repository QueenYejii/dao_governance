/// DAO Governance Module
///
/// Token-weighted on-chain governance:
///   1. Members stake governance tokens to gain voting power.
///   2. Any member with enough stake can submit a proposal.
///   3. Members vote FOR / AGAINST within the voting window.
///   4. After the deadline the proposal is queued, then executed after a time-lock.
module dao_addr::dao_governance {
    use std::signer;
    use std::string::{Self, String};
    use std::error;
    use std::vector;
    use aptos_framework::coin::{Self, Coin};
    use aptos_framework::aptos_coin::AptosCoin;
    use aptos_framework::event;
    use aptos_framework::timestamp;

    // ====== DAO Parameters ======
    /// Minimum tokens staked to submit a proposal (in octas)
    const MIN_PROPOSAL_STAKE: u64   = 1_000_000_00; // 10 APT
    /// Voting window in seconds
    const VOTING_PERIOD_SECS: u64   = 259_200;      // 3 days
    /// Time-lock delay before execution in seconds
    const TIMELOCK_SECS: u64        = 86_400;        // 1 day
    /// Quorum: at least 10% of total staked tokens must participate
    const QUORUM_BPS: u64           = 1000;
    const BPS: u64                  = 10000;

    // ====== Error Codes ======
    const EALREADY_INITIALIZED: u64 = 1;
    const EINSUFFICIENT_STAKE: u64  = 2;
    const ENOT_FOUND: u64           = 3;
    const EALREADY_VOTED: u64       = 4;
    const EVOTING_CLOSED: u64       = 5;
    const EVOTING_OPEN: u64         = 6;
    const ENOT_QUEUED: u64          = 7;
    const ETIMELOCK_ACTIVE: u64     = 8;
    const EQUORUM_NOT_MET: u64      = 9;
    const EPROPOSAL_REJECTED: u64   = 10;
    const EINVALID_AMOUNT: u64      = 11;

    // ====== Proposal States ======
    const STATE_ACTIVE: u8    = 0;
    const STATE_QUEUED: u8    = 1;
    const STATE_EXECUTED: u8  = 2;
    const STATE_REJECTED: u8  = 3;

    // ====== Structs ======

    struct Proposal has store, drop {
        id: u64,
        proposer: address,
        title: String,
        description: String,
        calldata: vector<u8>,    // arbitrary encoded action payload
        votes_for: u64,
        votes_against: u64,
        deadline: u64,           // voting ends at this timestamp
        queue_time: u64,         // when it was queued (0 if not yet)
        state: u8,
    }

    struct DaoRegistry has key {
        proposals: vector<Proposal>,
        next_id: u64,
        total_staked: u64,
        admin: address,
    }

    /// Per-member stake + vote tracking
    struct Member has key {
        staked: Coin<AptosCoin>,
        voted_proposals: vector<u64>,
    }

    // ====== Events ======

    #[event]
    struct ProposalSubmitted has drop, store {
        id: u64,
        proposer: address,
        title: String,
        deadline: u64,
    }

    #[event]
    struct VoteCast has drop, store {
        proposal_id: u64,
        voter: address,
        support: bool,
        weight: u64,
    }

    #[event]
    struct ProposalQueued has drop, store {
        proposal_id: u64,
        eta: u64,
    }

    #[event]
    struct ProposalExecuted has drop, store {
        proposal_id: u64,
    }

    // ====== Initialization ======

    public entry fun initialize(admin: &signer) {
        let addr = signer::address_of(admin);
        assert!(!exists<DaoRegistry>(addr), error::already_exists(EALREADY_INITIALIZED));
        move_to(admin, DaoRegistry {
            proposals: vector::empty(),
            next_id: 0,
            total_staked: 0,
            admin: addr,
        });
    }

    // ====== Staking ======

    /// Stake APT to become a voting member
    public entry fun stake(member: &signer, dao_addr: address, amount: u64) acquires DaoRegistry, Member {
        assert!(amount > 0, error::invalid_argument(EINVALID_AMOUNT));
        let member_addr = signer::address_of(member);
        let tokens = coin::withdraw<AptosCoin>(member, amount);
        let dao = borrow_global_mut<DaoRegistry>(dao_addr);
        dao.total_staked = dao.total_staked + amount;

        if (!exists<Member>(member_addr)) {
            move_to(member, Member { staked: tokens, voted_proposals: vector::empty() });
        } else {
            let m = borrow_global_mut<Member>(member_addr);
            coin::merge(&mut m.staked, tokens);
        };
    }

    /// Unstake APT (voting power reduced immediately)
    public entry fun unstake(member: &signer, dao_addr: address, amount: u64) acquires DaoRegistry, Member {
        assert!(amount > 0, error::invalid_argument(EINVALID_AMOUNT));
        let member_addr = signer::address_of(member);
        let m = borrow_global_mut<Member>(member_addr);
        assert!(coin::value(&m.staked) >= amount, error::resource_exhausted(EINSUFFICIENT_STAKE));
        let payout = coin::extract(&mut m.staked, amount);
        coin::deposit(member_addr, payout);
        let dao = borrow_global_mut<DaoRegistry>(dao_addr);
        if (dao.total_staked >= amount) { dao.total_staked = dao.total_staked - amount };
    }

    // ====== Proposals ======

    /// Submit a governance proposal (requires MIN_PROPOSAL_STAKE staked)
    public entry fun submit_proposal(
        proposer: &signer,
        dao_addr: address,
        title: vector<u8>,
        description: vector<u8>,
        calldata: vector<u8>,
    ) acquires DaoRegistry, Member {
        let proposer_addr = signer::address_of(proposer);
        let stake = voting_power(proposer_addr);
        assert!(stake >= MIN_PROPOSAL_STAKE, error::permission_denied(EINSUFFICIENT_STAKE));

        let dao = borrow_global_mut<DaoRegistry>(dao_addr);
        let now = timestamp::now_seconds();
        let deadline = now + VOTING_PERIOD_SECS;
        let id = dao.next_id;
        let title_str = string::utf8(title);

        vector::push_back(&mut dao.proposals, Proposal {
            id,
            proposer: proposer_addr,
            title: title_str,
            description: string::utf8(description),
            calldata,
            votes_for: 0,
            votes_against: 0,
            deadline,
            queue_time: 0,
            state: STATE_ACTIVE,
        });
        dao.next_id = id + 1;

        event::emit(ProposalSubmitted { id, proposer: proposer_addr, title: title_str, deadline });
    }

    // ====== Voting ======

    /// Cast a weighted vote (weight = staked tokens)
    public entry fun vote(
        voter: &signer,
        dao_addr: address,
        proposal_id: u64,
        support: bool,
    ) acquires DaoRegistry, Member {
        let voter_addr = signer::address_of(voter);
        let weight = voting_power(voter_addr);
        assert!(weight > 0, error::permission_denied(EINSUFFICIENT_STAKE));

        let member = borrow_global_mut<Member>(voter_addr);
        assert!(
            !vector::contains(&member.voted_proposals, &proposal_id),
            error::invalid_state(EALREADY_VOTED),
        );

        let dao = borrow_global_mut<DaoRegistry>(dao_addr);
        let proposal = get_proposal_mut(&mut dao.proposals, proposal_id);
        assert!(proposal.state == STATE_ACTIVE, error::invalid_state(EVOTING_CLOSED));
        assert!(timestamp::now_seconds() <= proposal.deadline, error::invalid_state(EVOTING_CLOSED));

        if (support) {
            proposal.votes_for = proposal.votes_for + weight;
        } else {
            proposal.votes_against = proposal.votes_against + weight;
        };

        vector::push_back(&mut member.voted_proposals, proposal_id);
        event::emit(VoteCast { proposal_id, voter: voter_addr, support, weight });
    }

    // ====== Queue & Execute ======

    /// Queue a successful proposal after its voting period ends
    public entry fun queue_proposal(
        _caller: &signer,
        dao_addr: address,
        proposal_id: u64,
    ) acquires DaoRegistry {
        let dao = borrow_global_mut<DaoRegistry>(dao_addr);
        let proposal = get_proposal_mut(&mut dao.proposals, proposal_id);

        assert!(proposal.state == STATE_ACTIVE, error::invalid_state(EVOTING_CLOSED));
        assert!(timestamp::now_seconds() > proposal.deadline, error::invalid_state(EVOTING_OPEN));

        let total_votes = proposal.votes_for + proposal.votes_against;
        let quorum = (dao.total_staked * QUORUM_BPS) / BPS;
        assert!(total_votes >= quorum, error::invalid_state(EQUORUM_NOT_MET));

        if (proposal.votes_for > proposal.votes_against) {
            proposal.state = STATE_QUEUED;
            proposal.queue_time = timestamp::now_seconds();
            let eta = proposal.queue_time + TIMELOCK_SECS;
            event::emit(ProposalQueued { proposal_id, eta });
        } else {
            proposal.state = STATE_REJECTED;
        };
    }

    /// Execute a queued proposal after the time-lock has elapsed
    public entry fun execute_proposal(
        _caller: &signer,
        dao_addr: address,
        proposal_id: u64,
    ) acquires DaoRegistry {
        let dao = borrow_global_mut<DaoRegistry>(dao_addr);
        let proposal = get_proposal_mut(&mut dao.proposals, proposal_id);

        assert!(proposal.state == STATE_QUEUED, error::invalid_state(ENOT_QUEUED));
        let eta = proposal.queue_time + TIMELOCK_SECS;
        assert!(timestamp::now_seconds() >= eta, error::invalid_state(ETIMELOCK_ACTIVE));

        proposal.state = STATE_EXECUTED;
        // In production: dispatch proposal.calldata to target contract
        event::emit(ProposalExecuted { proposal_id });
    }

    // ====== View Functions ======

    #[view]
    public fun voting_power(member_addr: address): u64 acquires Member {
        if (!exists<Member>(member_addr)) return 0;
        coin::value(&borrow_global<Member>(member_addr).staked)
    }

    #[view]
    public fun proposal_votes(dao_addr: address, proposal_id: u64): (u64, u64) acquires DaoRegistry {
        let dao = borrow_global<DaoRegistry>(dao_addr);
        let p = get_proposal(&dao.proposals, proposal_id);
        (p.votes_for, p.votes_against)
    }

    #[view]
    public fun proposal_state(dao_addr: address, proposal_id: u64): u8 acquires DaoRegistry {
        let dao = borrow_global<DaoRegistry>(dao_addr);
        get_proposal(&dao.proposals, proposal_id).state
    }

    #[view]
    public fun total_staked(dao_addr: address): u64 acquires DaoRegistry {
        borrow_global<DaoRegistry>(dao_addr).total_staked
    }

    // ====== Internal Helpers ======

    fun get_proposal_mut(proposals: &mut vector<Proposal>, id: u64): &mut Proposal {
        let i = 0; let len = vector::length(proposals);
        while (i < len) {
            let p = vector::borrow_mut(proposals, i);
            if (p.id == id) return p;
            i = i + 1;
        };
        abort error::not_found(ENOT_FOUND)
    }

    fun get_proposal(proposals: &vector<Proposal>, id: u64): &Proposal {
        let i = 0; let len = vector::length(proposals);
        while (i < len) {
            let p = vector::borrow(proposals, i);
            if (p.id == id) return p;
            i = i + 1;
        };
        abort error::not_found(ENOT_FOUND)
    }
}
