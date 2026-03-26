module jui::jui_on_sui;

use sui::coin;
use sui::url::new_unsafe_from_bytes;

public struct JUI_ON_SUI has drop {}

fun init(otw: JUI_ON_SUI, ctx: &mut TxContext) {
    let (mut treasury, metadata) = coin::create_currency(
        otw,
        9,
        b"JUI",
        b"Jui On Sui",
        b"Thou shalt not paper hand. The world’s first kosher meme coin has descended from Mount SUI — Zionist, based, and LP burned into the eternal flame. Oy Vey, welcome to the promised pump. 🔥✡️",
        option::some(new_unsafe_from_bytes(
            b"https://gateway.pinata.cloud/ipfs/QmNfMJWHvZvRsgCZk6LhmMBNyw7jAAqVewRvEBnXePSytF"
        )),
        ctx,
    );

    let total = coin::mint(&mut treasury, 1_000_000_000_000_000_000, ctx);
    transfer::public_transfer(total, ctx.sender());

    transfer::public_freeze_object(metadata);
    transfer::public_freeze_object(treasury);
}
