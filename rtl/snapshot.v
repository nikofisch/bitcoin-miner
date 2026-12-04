module snapshot (clk, rst, in_check, hit, nonce, hash_rev, nonce_shown, hash_shown, lz);
    input clk, rst;
    input in_check; // state == CHECK because nonce is incremented at the end of CHECK
    input hit; // target met for this nonce
    input [31:0] nonce;
    input [255:0] hash_rev; // Nonce and has_rev are the live changing values
    output reg [31:0] nonce_shown;
    output reg [255:0] hash_shown;
    output reg [8:0] lz;

    parameter DIV = 3_125_000; // 50 MHz / 16 Hz for VGA rendering

    reg [21:0] cnt;
    reg pending; // Flag for when a tick happened but FSM was not in CHECK state to be displayed
    wire tick = (cnt == DIV - 1);
    wire capture = in_check & (pending | hit); // Signal determining when to take a snapshot; ie when checking, hit is found, tick is due

    always @(posedge clk)
        if (rst) begin
            cnt <= 22'd0;
            pending <= 1'b0;
            nonce_shown <= 32'd0;
            hash_shown <= {256{1'b1}}; // Reads as no leading zeros until the first capture
        end else begin
            cnt <= tick ? 22'd0 : cnt + 1'b1; // Clock divider
            pending <= (pending | tick) & ~capture; // Sets pending for every tick, and clears upon a capture
            if (capture) begin // Copy the pair of displays for a capture
                nonce_shown <= nonce;
                hash_shown  <= hash_rev;
            end
        end

    // Full 256 bit down counter
    function [8:0] lz_fn; // Leading zero function
        input [255:0] h;
        integer k;
        reg seen; // Flag for first 1 bit
        begin
            lz_fn = 9'd0;
            seen  = 1'b0;
            for (k = 255; k >= 0; k = k - 1) // Counting down
                if (!seen) begin
                    if (h[k]) seen = 1'b1; // Set the flag for first 1 bit seen
                    else      lz_fn = lz_fn + 1'b1; // Increment the leading zero count
                end
        end
    endfunction

    // Actual synchronous display
    always @(posedge clk)
        if (rst) lz <= 9'd0;
    else     lz <= lz_fn(hash_shown); // Leading zero count always reflects the last captured hash on the clock edge
endmodule
