// snapshot.v -- slow, matched copy of the nonce and the hash for the VGA.
//
// The core finishes a nonce every ~4.7 us. The screen only needs ~16 updates a second, so:
//   * a divider raises "pending" every DIV clocks
//   * the next time the FSM is in CHECK, nonce and hash are copied TOGETHER
//   * if the check is a hit, they are copied immediately (even if not pending), so the
//     winning nonce and its hash are what stay on screen
// Why only in CHECK: the nonce is incremented at the end of CHECK, so during H1/H2 the digest
// still belongs to the previous nonce. In CHECK they always match.
//
// lz = number of leading zero bits of hash_shown (0..256), registered.

module snapshot (clk, rst, in_check, hit, nonce, hash_rev, nonce_shown, hash_shown, lz);
    input         clk, rst;
    input         in_check;          // state == CHECK
    input         hit;               // target met for this nonce
    input  [31:0] nonce;
    input  [255:0] hash_rev;         // digest in display order (leading zeros first)
    output reg [31:0]  nonce_shown;
    output reg [255:0] hash_shown;
    output reg [8:0]   lz;

    parameter DIV = 3_125_000;       // 50 MHz / 16 Hz

    reg [21:0] cnt;
    reg        pending;
    wire       tick    = (cnt == DIV - 1);
    wire       capture = in_check & (pending | hit);

    always @(posedge clk)
        if (rst) begin
            cnt         <= 22'd0;
            pending     <= 1'b0;
            nonce_shown <= 32'd0;
            hash_shown  <= {256{1'b1}};     // reads as 0 leading zeros until the first capture
        end else begin
            cnt     <= tick ? 22'd0 : cnt + 1'b1;
            pending <= (pending | tick) & ~capture;
            if (capture) begin
                nonce_shown <= nonce;
                hash_shown  <= hash_rev;
            end
        end

    // leading zero count: walk from the top bit until the first 1
    function [8:0] lz_fn;
        input [255:0] h;
        integer k;
        reg seen;
        begin
            lz_fn = 9'd0;
            seen  = 1'b0;
            for (k = 255; k >= 0; k = k - 1)
                if (!seen) begin
                    if (h[k]) seen = 1'b1;
                    else      lz_fn = lz_fn + 1'b1;
                end
        end
    endfunction

    always @(posedge clk)
        if (rst) lz <= 9'd0;
        else     lz <= lz_fn(hash_shown);
endmodule
