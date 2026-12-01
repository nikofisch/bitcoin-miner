module top_miner (
    CLOCK_50, KEY, SW, UART_RX, UART_TX, LEDR,
    HEX0, HEX1, HEX2, HEX3, HEX4, HEX5,
    VGA_R, VGA_G, VGA_B, VGA_CLK, VGA_HS, VGA_VS, VGA_BLANK_N, VGA_SYNC_N
    );

    input CLOCK_50;
    input [3:0] KEY;
    input [9:0] SW; // Retained for the board interface
    input UART_RX;
    output UART_TX;
    output [9:0] LEDR;
    output [6:0] HEX0, HEX1, HEX2, HEX3, HEX4, HEX5;

    output [7:0] VGA_R, VGA_G, VGA_B;
    output VGA_CLK, VGA_HS, VGA_VS, VGA_BLANK_N, VGA_SYNC_N;

    parameter DISPLAY_DIV = 6_250_000;
    parameter UART_DIV = 434;
    parameter [31:0] START_NONCE = 32'd0;
    parameter [31:0] RUN_STEP = 32'h1000_0000;

    wire clk;
    assign clk = CLOCK_50;

    // reset: async assert, synchronous release
    reg [1:0] rst_sync;
    always @(posedge clk or negedge KEY[0])
    if (!KEY[0]) rst_sync <= 2'b11;
    else rst_sync <= {rst_sync[0], 1'b0};
    wire rst;
    assign rst = rst_sync[1];

    // Synchronize KEY1 and detect a press on its falling edge.
    reg [1:0] key1_sync;
    reg key1_d;
    always @(posedge clk) begin
        if (rst) begin
            key1_sync <= 2'b11;
            key1_d <= 1'b1;
        end else begin
            key1_sync <= {key1_sync[0], KEY[1]};
            key1_d <= key1_sync[1];
        end
    end
    wire key1_pressed = key1_d && !key1_sync[1];

    // The host supplies all header bytes preceding the nonce.
    reg [863:0] job;
    reg [6:0] job_byte_count;
    wire [511:0] header_block = job[863:352];
    wire [95:0] header_tail = job[351:256];
    wire [255:0] target = job[255:0];

    // SHA-256
    wire [255:0] iv;
    sha256_iv iv_rom (.iv(iv));

    reg core_start;
    reg [511:0] core_block;
    reg [255:0] core_hin;
    wire [255:0] core_hout;
    wire core_done, core_busy;
    sha256_core core (.clk(clk), .rst(rst), .start(core_start),
    .block(core_block), .hin(core_hin),
    .hout(core_hout), .done(core_done), .busy(core_busy));

    // UART
    wire [7:0] rx_data;
    wire rx_valid, tx_busy;
    reg [7:0] tx_data;
    reg tx_start;
    uart_rx #(.DIV(UART_DIV)) urx (.clk(clk), .reset(rst), .rx(UART_RX),
    .data(rx_data), .valid(rx_valid));
    uart_tx #(.DIV(UART_DIV)) utx (.clk(clk), .reset(rst), .start(tx_start),
    .data(tx_data), .tx(UART_TX), .busy(tx_busy));

    // control FSM
    localparam MID_GO = 4'd0, MID_WAIT = 4'd1, H1_GO = 4'd2, H1_WAIT = 4'd3,
    H2_GO = 4'd4, H2_WAIT = 4'd5, CHECK = 4'd6,
    SEND_GO = 4'd7, SEND_WAIT = 4'd8, FOUND = 4'd9, LOAD_JOB = 4'd10;
    reg [3:0] state;
    reg [255:0] midstate, digest1, digest2;
    reg [5:0] tx_idx; // which of the 36 UART bytes

    wire found = (state == SEND_GO || state == SEND_WAIT || state == FOUND);
    wire waiting_for_job = (state == LOAD_JOB || state == FOUND);
    wire clear_partial_job = waiting_for_job && key1_pressed;
    wire load_byte = waiting_for_job && rx_valid && !clear_partial_job;

    reg [7:0] runs_done;
    reg [31:0] run_start;
    wire [31:0] start_val = START_NONCE + {24'd0, runs_done} * RUN_STEP;

    // nonce
    wire [31:0] nonce, shown;
    reg nonce_inc;
    wire nonce_clear = load_byte && (job_byte_count == 7'd107);
    nonce_counter nc (.clk(clk), .rst(rst), .clear(nonce_clear), .inc(nonce_inc),
    .start_val(start_val), .nonce(nonce));

    // header stores the nonce little-endian
    wire [31:0] nonce_le = {nonce[7:0], nonce[15:8], nonce[23:16], nonce[31:24]};
    // block 2 = 12 B tail + 4 B nonce + 0x80 + zeros + 64-bit length (80 B = 640 bits)
    wire [511:0] block2 = {header_tail, nonce_le, 8'h80, 312'd0, 64'd640};

    // target compare
    // Reverse the digest bytes to compare the Bitcoin hash as an unsigned integer.
    reg [255:0] hash_rev;
    integer i;
    always @(*) begin
        for (i = 0; i < 32; i = i + 1)
        hash_rev[8*i +: 8] = digest2[255 - 8*i -: 8];
    end

    wire hit = (hash_rev <= target);

    // The existing VGA input is five bits. Show the target's leading
    // zero count, capped at 31. The comparison still uses all 256 bits.
    function [4:0] target_leading_zeros;
        input [30:0] high_bits;
        integer bit_number;
        reg seen_one;
        begin
            target_leading_zeros = 0;
            seen_one = 1'b0;
            for (bit_number = 30; bit_number >= 0; bit_number = bit_number - 1) begin
                seen_one = seen_one || high_bits[bit_number];
                if (!seen_one)
                target_leading_zeros = target_leading_zeros + 1'b1;
            end
        end
    endfunction

    reg [4:0] target_n;

    // UART report: {nonce, hash_rev}, byte tx_idx
    wire [287:0] report = {nonce, hash_rev};

    // combinational control outputs
    always @(*) begin
        core_start = 1'b0;
        core_block = header_block;
        core_hin = iv;
        nonce_inc = 1'b0;
        tx_start = 1'b0;
        tx_data = report[287 - 8*tx_idx -: 8];
        case (state)
            MID_GO:
            core_start = 1'b1;
            H1_GO: begin
                core_start = 1'b1;
                core_block = block2;
                core_hin = midstate;
            end
            H2_GO: begin
                core_start = 1'b1;
                core_block = {digest1, 1'b1, 191'd0, 64'd256};
            end
            CHECK:
            nonce_inc = ~hit;
            SEND_GO:
            tx_start = 1'b1;
            default: ;
        endcase
    end

    // Update the state and save hash results on each rising edge.
    always @(posedge clk) begin
        if (rst) begin
            state <= LOAD_JOB;
            job <= 0;
            job_byte_count <= 0;
            midstate <= 0;
            digest1 <= 0;
            digest2 <= 0;
            tx_idx <= 0;
            runs_done <= 0;
            run_start <= START_NONCE;
            target_n <= 0;
        end else begin
            if (clear_partial_job) begin
                job_byte_count <= 0;
                target_n <= 0;
            end else if (load_byte) begin
                job <= {job[855:0], rx_data};
                if (nonce_clear)
                job_byte_count <= 0;
                else
                job_byte_count <= job_byte_count + 1'b1;
            end
            case (state)
                LOAD_JOB, FOUND: begin
                    if (nonce_clear) begin
                        run_start <= start_val;
                        tx_idx <= 0;
                        state <= MID_GO;
                    end else if (load_byte || clear_partial_job) begin
                        state <= LOAD_JOB;
                    end
                end
                MID_GO: begin
                    target_n <= target_leading_zeros(target[255:225]);
                    state <= MID_WAIT;
                end
                MID_WAIT: begin
                    if (core_done) begin
                        midstate <= core_hout;
                        state <= H1_GO;
                    end
                end
                H1_GO:
                state <= H1_WAIT;
                H1_WAIT: begin
                    if (core_done) begin
                        digest1 <= core_hout;
                        state <= H2_GO;
                    end
                end
                H2_GO:
                state <= H2_WAIT;
                H2_WAIT: begin
                    if (core_done) begin
                        digest2 <= core_hout;
                        state <= CHECK;
                    end
                end
                CHECK: begin
                    if (hit) begin
                        tx_idx <= 0;
                        runs_done <= runs_done + 1'b1;
                        state <= SEND_GO;
                    end else begin
                        state <= H1_GO;
                    end
                end
                SEND_GO:
                state <= SEND_WAIT;
                SEND_WAIT: begin
                    if (!tx_busy) begin
                        if (tx_idx == 6'd35) begin
                            state <= FOUND;
                        end else begin
                            tx_idx <= tx_idx + 1'b1;
                            state <= SEND_GO;
                        end
                    end
                end
                default:
                state <= LOAD_JOB;
            endcase
        end
    end

    // HEX display
    nonce_display #(.DIV(DISPLAY_DIV)) nd (.clk(clk), .rst(rst), .found(found),
    .nonce(nonce), .shown(shown));
    hex7seg h0 (shown[3:0], HEX0);
    hex7seg h1 (shown[7:4], HEX1);
    hex7seg h2 (shown[11:8], HEX2);
    hex7seg h3 (shown[15:12], HEX3);
    hex7seg h4 (shown[19:16], HEX4);
    hex7seg h5 (shown[23:20], HEX5);

    // VGA dashboard and matched snapshot of the tested nonce and hash.
    wire [31:0] v_nonce;
    wire [255:0] v_hash;
    wire [8:0] v_lz;
    wire [8:0] vga_x, vga_colour;
    wire [7:0] vga_y;
    wire vga_write;

    snapshot snap (
    .clk(clk), .rst(rst), .in_check(state == CHECK), .hit(hit),
    .nonce(nonce), .hash_rev(hash_rev),
    .nonce_shown(v_nonce), .hash_shown(v_hash), .lz(v_lz)
    );
    vga_painter paint (
    .clk(clk), .rst(rst), .state(state), .nonce_shown(v_nonce),
    .hash_shown(v_hash), .lz(v_lz), .target_n(target_n),
    .start_nonce(run_start), .runs_done(runs_done), .tx_idx(tx_idx),
    .x(vga_x), .y(vga_y), .colour(vga_colour), .write(vga_write)
    );
    vga_adapter VGA (
    .resetn(~rst), .clock(clk), .color(vga_colour), .x(vga_x), .y(vga_y),
    .write(vga_write), .VGA_R(VGA_R), .VGA_G(VGA_G), .VGA_B(VGA_B),
    .VGA_HS(VGA_HS), .VGA_VS(VGA_VS), .VGA_BLANK_N(VGA_BLANK_N),
    .VGA_SYNC_N(VGA_SYNC_N), .VGA_CLK(VGA_CLK)
    );
    defparam VGA.RESOLUTION = "320x240";
    defparam VGA.COLOR_DEPTH = 9;
    defparam VGA.BACKGROUND_IMAGE = "./miner_bg_320_9.mif";

    // LEDs
    assign LEDR[9] = found;
    assign LEDR[8] = (state <= CHECK);
    assign LEDR[7] = tx_busy;
    assign LEDR[6:4] = 3'b0;
    assign LEDR[3:0] = state;
endmodule
