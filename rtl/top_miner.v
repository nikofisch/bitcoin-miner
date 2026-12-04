module top_miner (
    CLOCK_50, KEY, SW, UART_RX, UART_TX, LEDR,
    HEX0, HEX1, HEX2, HEX3, HEX4, HEX5,
    VGA_R, VGA_G, VGA_B, VGA_CLK, VGA_HS, VGA_VS, VGA_BLANK_N, VGA_SYNC_N
    );

    input CLOCK_50;
    input [3:0] KEY;
    input [9:0] SW; // Retained for the board interface, but not used
    input UART_RX; // Receiving bytes from PC
    output UART_TX; // Transmitting bytes to PC
    output [9:0] LEDR;
    output [6:0] HEX0, HEX1, HEX2, HEX3, HEX4, HEX5;

    output [7:0] VGA_R, VGA_G, VGA_B; // 8-bit RED, GREEN, BLUE colour intensities
    output VGA_CLK, VGA_HS, VGA_VS, VGA_BLANK_N, VGA_SYNC_N; // VGA adapter ports

    parameter DISPLAY_DIV = 6_250_000; // 8 Hz sampling on the nonce for the hex display
    parameter UART_DIV = 434; // UART bit rate
    parameter [31:0] START_NONCE = 32'd0; // Nonce value begins counting from 0
    parameter [31:0] RUN_STEP = 32'h1000_0000; // Paraemter for inbetween runs restarting to generate a new starting point

    wire clk;
    assign clk = CLOCK_50;

    reg [1:0] rst_sync; // 2 bit shift register synchronizing the reset with the clock edge
    always @(posedge clk or negedge KEY[0])
        if (!KEY[0]) 
            rst_sync <= 2'b11; // Asynchronous reset via KEY[0]
        else 
            rst_sync <= {rst_sync[0], 1'b0}; // Synchronous release to avoid removal time/setup time violation
    wire rst;
    assign rst = rst_sync[1]; // Staggering the rst to a clockedge

    // Synchronize KEY1 and detect a press on its falling edge.
    reg [1:0] key1_sync; // 2 bit shift register synchronizing the KEY[1] reset with the clock edge
    reg key1_d;
    always @(posedge clk) begin
        if (rst) begin
            key1_sync <= 2'b11;
            key1_d <= 1'b1;
        end else begin
            key1_sync <= {key1_sync[0], KEY[1]};
            key1_d <= key1_sync[1]; // Tells that key1 has been pressed or not from the previous cycle
        end
    end
    wire key1_pressed = key1_d && !key1_sync[1]; // Comparing to tell when KEY[1] is actually pressed or not

    // UART Block Info
    reg [863:0] job; // Sent over UART one byte at a time
    reg [6:0] job_byte_count; // Tracking how many bytes have arrived stopping at 108
    wire [511:0] header_block = job[863:352]; // 64 byte block header that gets hashed
    wire [95:0] header_tail = job[351:256]; // 12 byte remains with padding and where the nonce gets inserted
    wire [255:0] target = job[255:0]; // 32 byte target value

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
                      .hout(core_hout), .done(core_done), .busy(core_busy)); // Instantiating the sha_256 core module

    // UART
    wire [7:0] rx_data;
    wire rx_valid, tx_busy;
    reg [7:0] tx_data;
    reg tx_start;
    uart_rx #(.DIV(UART_DIV)) urx (.clk(clk), .reset(rst), .rx(UART_RX),
    .data(rx_data), .valid(rx_valid));
    uart_tx #(.DIV(UART_DIV)) utx (.clk(clk), .reset(rst), .start(tx_start),
    .data(tx_data), .tx(UART_TX), .busy(tx_busy));

    // Control FSM for entire mining procedure
    localparam MID_GO = 4'd0, MID_WAIT = 4'd1, H1_GO = 4'd2, H1_WAIT = 4'd3,
    H2_GO = 4'd4, H2_WAIT = 4'd5, CHECK = 4'd6, 
    SEND_GO = 4'd7, SEND_WAIT = 4'd8, FOUND = 4'd9, LOAD_JOB = 4'd10;
    reg [3:0] state;
    reg [255:0] midstate, digest1, digest2;
    reg [5:0] tx_idx; // which of the 36 UART bytes

    wire found = (state == SEND_GO || state == SEND_WAIT || state == FOUND);
    wire waiting_for_job = (state == LOAD_JOB || state == FOUND); // Not currently working on a job if its loading a job or finished a job
    wire clear_partial_job = waiting_for_job && key1_pressed; // KEY[1] was pressed and the FSM happens to be sitting in LOAD_JOB/FOUND state
    wire load_byte = waiting_for_job && rx_valid && !clear_partial_job; // Valid receving byte from UART

    reg [7:0] runs_done;
    reg [31:0] run_start;
    wire [31:0] start_val = START_NONCE + {24'd0, runs_done} * RUN_STEP; // Changing the starting value after sequential runs via RUN_STEP

    // nonce
    wire [31:0] nonce, shown; // 32 bits each for the current nonce and the one displayed on HEX
    reg nonce_inc;
    wire nonce_clear = load_byte && (job_byte_count == 7'd107); // When the 108th byte is loaded in
    nonce_counter nc (.clk(clk), .rst(rst), .clear(nonce_clear), .inc(nonce_inc),
    .start_val(start_val), .nonce(nonce));
    // Nonce counter module instantiation
    
    wire [31:0] nonce_le = {nonce[7:0], nonce[15:8], nonce[23:16], nonce[31:24]}; // Least significant byte order storage for insertion into block 2
    wire [511:0] block2 = {header_tail, nonce_le, 8'h80, 312'd0, 64'd640}; // block 2 = 12 B tail + 4 byte nonce + 0x80 + zeros + 64-bit length (80 B = 640 bits)

    // target compare
    reg [255:0] hash_rev;
    integer i;
    always @(*) begin
        for (i = 0; i < 32; i = i + 1)
            hash_rev[8*i +: 8] = digest2[255 - 8*i -: 8]; // Reverse the digest bytes to compare the Bitcoin hash as an unsigned integer
    end

    wire hit = (hash_rev <= target); // The check comparing the hash vs the target value each iteration

    // Establishing the number of leading zeros for target value; purely for VGA
    function [4:0] target_leading_zeros;
        input [30:0] high_bits; // 31 bits for target value
        integer bit_number;
        reg seen_one;
        begin
            target_leading_zeros = 0;
            seen_one = 1'b0;
            for (bit_number = 30; bit_number >= 0; bit_number = bit_number - 1) begin // Scanning from top to bottom for 31 bits
                seen_one = seen_one || high_bits[bit_number]; // Flag set to true for counting the number of leading zeros
                if (!seen_one)
                target_leading_zeros = target_leading_zeros + 1'b1; // Increment until first 1 bit is seen
            end
        end
    endfunction

    reg [4:0] target_n;

    // UART report: {nonce, hash_rev}, byte tx_idx
    wire [287:0] report = {nonce, hash_rev};

    // Combinational control outputs for the next-state logic
    always @(*) begin
        core_start = 1'b0;
        core_block = header_block;
        core_hin = iv;
        nonce_inc = 1'b0;
        tx_start = 1'b0;
        tx_data = report[287 - 8*tx_idx -: 8];
        case (state) // Given a state, we define the necessary control signals
            MID_GO:
            core_start = 1'b1; // Sets start to 1; hashing the first SHA-256 block of the header
            H1_GO: begin
                core_start = 1'b1; 
                core_block = block2; // Hashing the second SHA-256 block of the header 
                core_hin = midstate; // Continute from where MID_GO left off in the first block
            end
            H2_GO: begin
                core_start = 1'b1;
                core_block = {digest1, 1'b1, 191'd0, 64'd256}; // digest1 is hashed with a mandatory padding start and the length of the digest; fixed pattern from SHA-256
            end
            CHECK:
            nonce_inc = ~hit; // Increment of a new nonce occurs only on a miss
            SEND_GO:
                tx_start = 1'b1; // Send one byte
            default: ;
        endcase
    end

    // Update the state and save hash results on each rising edge.
    always @(posedge clk) begin
        if (rst) begin
            state <= LOAD_JOB; // Begin loading the job and set all parameters to starting values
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
            if (clear_partial_job) begin // Clear job info to 0 while finishing or receiving job
                job_byte_count <= 0;
                target_n <= 0;
            end else if (load_byte) begin 
                job <= {job[855:0], rx_data}; // Load in all the receiving bytes into job
                if (nonce_clear)
                job_byte_count <= 0;
                else
                job_byte_count <= job_byte_count + 1'b1; // Increment the count until 108 bytes received
            end
            case (state)
                LOAD_JOB, FOUND: begin // Both states are waiting for a job
                    if (nonce_clear) begin // 108th byte lands
                        run_start <= start_val;
                        tx_idx <= 0;
                        state <= MID_GO;
                    end else if (load_byte || clear_partial_job) begin
                        state <= LOAD_JOB; // If byte arrived or abort happened return here; also this is the arrival from FOUND state
                    end
                end
                MID_GO: begin
                    target_n <= target_leading_zeros(target[255:225]); // Instantiate target_n of leading zeros from the top 31 bits of target
                    state <= MID_WAIT;
                end
                MID_WAIT: begin
                    if (core_done) begin
                        midstate <= core_hout; // Save the result into midstate
                        state <= H1_GO;
                    end
                end
                H1_GO:
                state <= H1_WAIT;
                H1_WAIT: begin
                    if (core_done) begin
                        digest1 <= core_hout; // Save the result of the full hash, continuing off from midstate 
                        state <= H2_GO;
                    end
                end
                H2_GO:
                state <= H2_WAIT;
                H2_WAIT: begin
                    if (core_done) begin
                        digest2 <= core_hout; // Save the result into digest2
                        state <= CHECK;
                    end
                end
                CHECK: begin
                    if (hit) begin
                        tx_idx <= 0;
                        runs_done <= runs_done + 1'b1;
                        state <= SEND_GO;
                    end else begin
                        state <= H1_GO; // Loop back to H1_GO since the header's first block hasn't changed, only the nonce in block2 has
                    end
                end
                SEND_GO:
                state <= SEND_WAIT; // Pulse tx_start in combinational FSM
                SEND_WAIT: begin
                    if (!tx_busy) begin // Byte is finished sending?
                        if (tx_idx == 6'd35) begin
                            state <= FOUND; // If all 36 bytes are sent then move to found; {nonce, hash_rev} is 4 + 32 = 36 bytes
                        end else begin
                            tx_idx <= tx_idx + 1'b1; // Increment until everything is sent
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
                                           .nonce(nonce), .shown(shown)); // Instantiate the nonce_display modules
    // Each HEX displayer taking 4 bytes for hexadeciaml value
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

    // Instantiate all the VGA modules for the display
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
    
    // Define vga_adapter parameters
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
