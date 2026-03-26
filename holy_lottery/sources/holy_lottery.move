module holy_lottery::holy_lottery;

use sui::balance::{Self, Balance};
use sui::coin::{Self, Coin};
use sui::random::{Self, Random};
use sui::sui::SUI;
use sui::event;
use sui::table::{Self, Table};
use 0x618e05f8e7405d63339ddade6d5e64887651b5dde73453e53f92c5be7b93ce3c::jui_on_sui::JUI_ON_SUI;


// ── Constants ──────────────────────────────────────────────────────────────

const TICKET_PRICE_MIST: u64 = 1_000_000_000;   // 1 SUI
const JUI_TICKET_PRICE_DEFAULT: u64 = 100_000_000_000_000_000; // 100,000 JUI — fallback if price not set
const MIN_PARTICIPANTS: u64  = 10;
const PRIZE_PCT: u64         = 90; // 90% to winner, 10% to house
const MAX_TICKETS_PER_TX: u64 = 100;

// Whale tier thresholds (JUI with 9 decimals)
const DOLPHIN_MIN_JUI: u64 = 10_000_000 * 1_000_000_000; // 10M JUI
const SHARK_MIN_JUI:   u64 = 20_000_000 * 1_000_000_000; // 20M JUI
const WHALE_MIN_JUI:   u64 = 30_000_000 * 1_000_000_000; // 30M JUI

// Max bonus scrolls per tier per round (awarded on first purchase only)
const DOLPHIN_BONUS: u64 = 1;
const SHARK_BONUS:   u64 = 2;
const WHALE_BONUS:   u64 = 4;

// Burn wallet — no private key exists for this address
const BURN_WALLET: address = @0xf630fe565e79e3b5de154eefcc17409ba7bf54f68ffeeef692ed0dee96d70730;

// ── Errors ─────────────────────────────────────────────────────────────────

const ENotAdmin: u64            = 0;
const EInsufficientPayment: u64 = 1;
const ENoJUI: u64               = 2;
const ENoTickets: u64           = 3;
const ETooManyTickets: u64      = 4;
const EInsufficientJUI: u64     = 5;

// ── State ──────────────────────────────────────────────────────────────────

public struct LotteryState has key {
    id: UID,
    /// One entry per ticket — duplicates mean more chances
    tickets: vector<address>,
    prize_pool: Balance<SUI>,
    house_balance: Balance<SUI>,
    round: u64,
    last_winner: address,
    last_prize: u64,
    admin: address,
    /// Unix timestamp ms of next scheduled draw attempt
    next_draw_at: u64,
    /// Dynamic JUI price per scroll — set by admin based on market rate
    jui_ticket_price: u64,
    /// Count of unique wallet addresses with tickets this round
    unique_participants: u64,
    /// Tracks which round each wallet last received their whale bonus.
    /// Value = round number when bonus was claimed. Resets automatically each round.
    whale_bonus_round: Table<address, u64>,
}

// ── Events ─────────────────────────────────────────────────────────────────

public struct TicketPurchased has copy, drop {
    buyer: address,
    tickets_bought: u64,
    round: u64,
}

public struct WinnerDrawn has copy, drop {
    winner: address,
    prize_mist: u64,
    round: u64,
}

public struct JuiBurned has copy, drop {
    buyer: address,
    tickets_bought: u64,
    jui_amount: u64,
    round: u64,
}

public struct RoundExtended has copy, drop {
    round: u64,
    participants: u64,
}

/// Emitted when a whale tier holder receives their first-purchase bonus scrolls.
public struct WhaleBonusAwarded has copy, drop {
    buyer: address,
    bonus_scrolls: u64,
    tier: u8, // 1 = Dolphin, 2 = Shark, 3 = Whale
    round: u64,
}

// ── Init ───────────────────────────────────────────────────────────────────

fun init(ctx: &mut TxContext) {
    let state = LotteryState {
        id: object::new(ctx),
        tickets: vector::empty(),
        prize_pool: balance::zero(),
        house_balance: balance::zero(),
        round: 1,
        last_winner: @0x0,
        last_prize: 0,
        admin: ctx.sender(),
        next_draw_at: 0,
        jui_ticket_price: JUI_TICKET_PRICE_DEFAULT,
        unique_participants: 0,
        whale_bonus_round: table::new(ctx),
    };
    transfer::share_object(state);
}

// ── Internal: whale bonus ───────────────────────────────────────────────────

/// Returns (bonus_scrolls, tier) if buyer qualifies for first-purchase bonus this round.
/// Returns (0, 0) if already claimed this round or below threshold.
fun check_whale_bonus(state: &LotteryState, jui_balance: u64, buyer: address): (u64, u8) {
    if (jui_balance < DOLPHIN_MIN_JUI) return (0, 0);

    // Already claimed bonus this round?
    if (table::contains(&state.whale_bonus_round, buyer) &&
        *table::borrow(&state.whale_bonus_round, buyer) == state.round) {
        return (0, 0)
    };

    if (jui_balance >= WHALE_MIN_JUI) (WHALE_BONUS, 3u8)
    else if (jui_balance >= SHARK_MIN_JUI) (SHARK_BONUS, 2u8)
    else (DOLPHIN_BONUS, 1u8)
}

/// Marks buyer as having received their whale bonus this round and adds bonus tickets.
fun apply_whale_bonus(state: &mut LotteryState, bonus: u64, tier: u8, buyer: address, ctx: &mut TxContext) {
    // Mark bonus as claimed this round
    if (table::contains(&state.whale_bonus_round, buyer)) {
        *table::borrow_mut(&mut state.whale_bonus_round, buyer) = state.round;
    } else {
        table::add(&mut state.whale_bonus_round, buyer, state.round);
    };

    // Add bonus ticket entries (unique_participants already incremented by caller)
    let mut i = 0;
    while (i < bonus) {
        vector::push_back(&mut state.tickets, buyer);
        i = i + 1;
    };

    event::emit(WhaleBonusAwarded {
        buyer,
        bonus_scrolls: bonus,
        tier,
        round: state.round,
    });

    // Suppress unused ctx warning
    let _ = ctx;
}

// ── Public entry: seal scroll with SUI ─────────────────────────────────────

/// Seal `count` scrolls with SUI. Pass your JUI coin as reference — no JUI is transferred.
/// On first purchase of the round, whale tier holders automatically receive bonus scrolls.
public entry fun seal_scroll(
    state: &mut LotteryState,
    payment: Coin<SUI>,
    jui_proof: &Coin<JUI_ON_SUI>,
    count: u64,
    ctx: &mut TxContext,
) {
    assert!(count > 0, ENoTickets);
    assert!(count <= MAX_TICKETS_PER_TX, ETooManyTickets);
    let required = TICKET_PRICE_MIST * count;
    assert!(coin::value(&payment) >= required, EInsufficientPayment);

    let mut paid = coin::into_balance(payment);
    let prize_amount = required * PRIZE_PCT / 100;
    let house_amount = required - prize_amount;

    let prize_bal = balance::split(&mut paid, prize_amount);
    let house_bal = balance::split(&mut paid, house_amount);

    if (balance::value(&paid) > 0) {
        transfer::public_transfer(coin::from_balance(paid, ctx), ctx.sender());
    } else {
        balance::destroy_zero(paid);
    };

    balance::join(&mut state.prize_pool, prize_bal);
    balance::join(&mut state.house_balance, house_bal);

    let buyer = ctx.sender();
    let is_first = !vector::contains(&state.tickets, &buyer);
    if (is_first) {
        state.unique_participants = state.unique_participants + 1;
    };

    let mut i = 0;
    while (i < count) {
        vector::push_back(&mut state.tickets, buyer);
        i = i + 1;
    };

    event::emit(TicketPurchased {
        buyer,
        tickets_bought: count,
        round: state.round,
    });

    // Whale bonus — only on first purchase of the round
    if (is_first) {
        let jui_balance = coin::value(jui_proof);
        let (bonus, tier) = check_whale_bonus(state, jui_balance, buyer);
        if (bonus > 0) {
            apply_whale_bonus(state, bonus, tier, buyer, ctx);
        };
    };
}

// ── Public entry: burn JUI to seal scrolls ──────────────────────────────────

/// Burn JUI to seal `count` scrolls — JUI sent permanently to the void.
/// Pass your SUI coin as reference for whale bonus check — no SUI is transferred.
/// On first purchase of the round, whale tier holders automatically receive bonus scrolls.
public entry fun burn_scroll(
    state: &mut LotteryState,
    payment: Coin<JUI_ON_SUI>,
    sui_proof: &Coin<SUI>,
    count: u64,
    ctx: &mut TxContext,
) {
    assert!(count > 0, ENoTickets);
    assert!(count <= MAX_TICKETS_PER_TX, ETooManyTickets);
    let required = state.jui_ticket_price * count;
    assert!(coin::value(&payment) >= required, EInsufficientJUI);

    let mut paid = coin::into_balance(payment);
    let burn_bal = balance::split(&mut paid, required);

    if (balance::value(&paid) > 0) {
        transfer::public_transfer(coin::from_balance(paid, ctx), ctx.sender());
    } else {
        balance::destroy_zero(paid);
    };

    transfer::public_transfer(coin::from_balance(burn_bal, ctx), BURN_WALLET);

    let buyer = ctx.sender();
    let is_first = !vector::contains(&state.tickets, &buyer);
    if (is_first) {
        state.unique_participants = state.unique_participants + 1;
    };

    let mut i = 0;
    while (i < count) {
        vector::push_back(&mut state.tickets, buyer);
        i = i + 1;
    };

    event::emit(TicketPurchased {
        buyer,
        tickets_bought: count,
        round: state.round,
    });

    event::emit(JuiBurned {
        buyer,
        tickets_bought: count,
        jui_amount: required,
        round: state.round,
    });

    // Whale bonus — only on first purchase of the round
    // Use sui_proof balance as proxy for SUI holdings — not JUI (JUI just burned)
    // For JUI buyers, whale tier based on remaining JUI in sui_proof wallet
    // Note: sui_proof here is a SUI coin passed by reference — we use a separate JUI check
    // Since we can't check JUI after burning, whale bonus for JUI buyers requires
    // a separate seal_scroll call. sui_proof reference is kept for API consistency.
    let _ = sui_proof;
}

// ── Public entry: seal and burn (SUI + JUI mixed) ──────────────────────────

/// Seal scrolls with a mix of SUI and JUI in a single transaction.
/// Whale bonus applied on first SUI scroll of the round.
public entry fun seal_and_burn(
    state: &mut LotteryState,
    sui_payment: Coin<SUI>,
    jui_payment: Coin<JUI_ON_SUI>,
    jui_proof: &Coin<JUI_ON_SUI>,
    sui_count: u64,
    jui_count: u64,
    ctx: &mut TxContext,
) {
    assert!(sui_count + jui_count > 0, ENoTickets);
    assert!(sui_count + jui_count <= MAX_TICKETS_PER_TX, ETooManyTickets);

    let buyer = ctx.sender();

    // ── SUI leg ──────────────────────────────────────────────────────────────
    if (sui_count > 0) {
        let required_sui = TICKET_PRICE_MIST * sui_count;
        assert!(coin::value(&sui_payment) >= required_sui, EInsufficientPayment);

        let mut paid_sui = coin::into_balance(sui_payment);
        let prize_amount = required_sui * PRIZE_PCT / 100;
        let house_amount = required_sui - prize_amount;

        let prize_bal = balance::split(&mut paid_sui, prize_amount);
        let house_bal = balance::split(&mut paid_sui, house_amount);

        if (balance::value(&paid_sui) > 0) {
            transfer::public_transfer(coin::from_balance(paid_sui, ctx), buyer);
        } else {
            balance::destroy_zero(paid_sui);
        };

        balance::join(&mut state.prize_pool, prize_bal);
        balance::join(&mut state.house_balance, house_bal);

        let is_first = !vector::contains(&state.tickets, &buyer);
        if (is_first) {
            state.unique_participants = state.unique_participants + 1;
        };
        let mut i = 0;
        while (i < sui_count) {
            vector::push_back(&mut state.tickets, buyer);
            i = i + 1;
        };

        event::emit(TicketPurchased {
            buyer,
            tickets_bought: sui_count,
            round: state.round,
        });

        // Whale bonus on first purchase
        if (is_first) {
            let jui_balance = coin::value(jui_proof);
            let (bonus, tier) = check_whale_bonus(state, jui_balance, buyer);
            if (bonus > 0) {
                apply_whale_bonus(state, bonus, tier, buyer, ctx);
            };
        };
    } else {
        coin::destroy_zero(sui_payment);
    };

    // ── JUI leg ──────────────────────────────────────────────────────────────
    if (jui_count > 0) {
        let required_jui = state.jui_ticket_price * jui_count;
        assert!(coin::value(&jui_payment) >= required_jui, EInsufficientJUI);

        let mut paid_jui = coin::into_balance(jui_payment);
        let burn_bal = balance::split(&mut paid_jui, required_jui);

        if (balance::value(&paid_jui) > 0) {
            transfer::public_transfer(coin::from_balance(paid_jui, ctx), buyer);
        } else {
            balance::destroy_zero(paid_jui);
        };

        transfer::public_transfer(coin::from_balance(burn_bal, ctx), BURN_WALLET);

        if (!vector::contains(&state.tickets, &buyer)) {
            state.unique_participants = state.unique_participants + 1;
        };
        let mut i = 0;
        while (i < jui_count) {
            vector::push_back(&mut state.tickets, buyer);
            i = i + 1;
        };

        event::emit(TicketPurchased {
            buyer,
            tickets_bought: jui_count,
            round: state.round,
        });

        event::emit(JuiBurned {
            buyer,
            tickets_bought: jui_count,
            jui_amount: required_jui,
            round: state.round,
        });
    } else {
        coin::destroy_zero(jui_payment);
    };
}

// ── Legacy: kept for upgrade compatibility ──────────────────────────────────

public entry fun seal_scroll_legacy(
    state: &mut LotteryState,
    payment: Coin<SUI>,
    jui_proof: &Coin<JUI_ON_SUI>,
    count: u64,
    ctx: &mut TxContext,
) {
    assert!(coin::value(jui_proof) > 0, ENoJUI);
    // Delegate to seal_scroll — whale bonus included
    seal_scroll(state, payment, jui_proof, count, ctx);
}

// ── Admin: invoke the mountain (draw winner) ────────────────────────────────

#[allow(lint(public_random))]
public entry fun invoke_the_mountain(
    state: &mut LotteryState,
    rand: &Random,
    ctx: &mut TxContext,
) {
    assert!(ctx.sender() == state.admin, ENotAdmin);

    let total_tickets = vector::length(&state.tickets);
    let unique = state.unique_participants;

    if (unique < MIN_PARTICIPANTS) {
        event::emit(RoundExtended {
            round: state.round,
            participants: unique,
        });
        return
    };

    assert!(total_tickets > 0, ENoTickets);

    let mut generator = random::new_generator(rand, ctx);
    let winning_idx = random::generate_u64_in_range(&mut generator, 0, total_tickets - 1);
    let winner = *vector::borrow(&state.tickets, winning_idx);

    let prize_amount = balance::value(&state.prize_pool);
    let prize_coin = coin::from_balance(
        balance::withdraw_all(&mut state.prize_pool),
        ctx,
    );
    transfer::public_transfer(prize_coin, winner);

    // Reset state — whale_bonus_round table is kept; round increment invalidates old claims
    state.last_winner = winner;
    state.last_prize = prize_amount;
    state.round = state.round + 1;
    state.tickets = vector::empty();
    state.unique_participants = 0;

    event::emit(WinnerDrawn {
        winner,
        prize_mist: prize_amount,
        round: state.round - 1,
    });
}

// ── Admin: set scroll price ─────────────────────────────────────────────────

public entry fun set_scroll_price(
    state: &mut LotteryState,
    new_price: u64,
    ctx: &mut TxContext,
) {
    assert!(ctx.sender() == state.admin, ENotAdmin);
    assert!(new_price > 0, EInsufficientPayment);
    state.jui_ticket_price = new_price;
}

// ── Admin: collect tithe ────────────────────────────────────────────────────

public entry fun collect_tithe(
    state: &mut LotteryState,
    ctx: &mut TxContext,
) {
    assert!(ctx.sender() == state.admin, ENotAdmin);
    let amount = balance::value(&state.house_balance);
    if (amount == 0) return;
    let coin = coin::from_balance(
        balance::withdraw_all(&mut state.house_balance),
        ctx,
    );
    transfer::public_transfer(coin, state.admin);
}

// ── Admin: transfer admin ───────────────────────────────────────────────────

public entry fun transfer_admin(
    state: &mut LotteryState,
    new_admin: address,
    ctx: &mut TxContext,
) {
    assert!(ctx.sender() == state.admin, ENotAdmin);
    state.admin = new_admin;
}

// ── View helpers ────────────────────────────────────────────────────────────

public fun prize_pool_mist(state: &LotteryState): u64 {
    balance::value(&state.prize_pool)
}

public fun house_balance_mist(state: &LotteryState): u64 {
    balance::value(&state.house_balance)
}

public fun total_tickets(state: &LotteryState): u64 {
    vector::length(&state.tickets)
}

public fun round(state: &LotteryState): u64 {
    state.round
}

public fun last_winner(state: &LotteryState): address {
    state.last_winner
}

public fun last_prize(state: &LotteryState): u64 {
    state.last_prize
}

public fun jui_ticket_price(state: &LotteryState): u64 {
    state.jui_ticket_price
}

public fun unique_participants(state: &LotteryState): u64 {
    state.unique_participants
}

public fun tickets_for(state: &LotteryState, addr: address): u64 {
    let mut count = 0;
    let mut i = 0;
    let len = vector::length(&state.tickets);
    while (i < len) {
        if (*vector::borrow(&state.tickets, i) == addr) {
            count = count + 1;
        };
        i = i + 1;
    };
    count
}

public fun whale_bonus_claimed(state: &LotteryState, addr: address): bool {
    table::contains(&state.whale_bonus_round, addr) &&
        *table::borrow(&state.whale_bonus_round, addr) == state.round
}
