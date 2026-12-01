// vga_painter.v -- draws the miner's live numbers onto the course VGA adapter.
//
// The adapter owns a video memory: you hand it one pixel at a time as (x, y, colour, write)
// and it scans that memory out to the monitor. So this module is a DRAWING circuit, the same
// idea as the box in vga_demo.v, except the "object" it draws is a character cell.
//
// Screen: RESOLUTION = "320x240", COLOR_DEPTH = 9. The adapter draws each 320x240 pixel as a
// 2x2 block on the real 640x480 display, so an 8x8 character appears 16x16 on the monitor.
// That gives a 40 x 30 grid of readable characters.
//
// The STATIC labels are not drawn here. They are pre-rendered into miner_bg_320_9.mif, which
// the adapter loads into its video memory when the FPGA is programmed, so they are on screen
// immediately. This module only repaints the 201 cells whose contents change, 16 times a
// second. gen_vga_data.py builds the MIF and the LAYOUT below from one table, so they match.
//
// Drawing one cell takes 67 clocks: 1 to address the label ROM, 1 to read the character code
// and address the font ROM, 64 to write the 8x8 pixels, 1 to step to the next cell. A full
// repaint is 201 x 67 = 13,467 clocks = 0.27 ms, about 0.4% of the time at 16 Hz. The rest of
// the time `write` is low and the adapter just displays what is already in its memory.

module vga_painter (
    clk, rst,
    state, nonce_shown, hash_shown, lz, target_n, start_nonce, runs_done, tx_idx,
    x, y, colour, write
);
    input         clk, rst;                   // 50 MHz
    input  [3:0]  state;                      // top_miner FSM state (7,8 = sending, 9 = found)
    input  [31:0] nonce_shown;                // sampled nonce
    input  [255:0] hash_shown;                // sampled hash, display order (zeros first)
    input  [8:0]  lz;                         // leading zero bits of hash_shown
    input  [4:0]  target_n;                   // SW[4:0]
    input  [31:0] start_nonce;                // nonce this run started from
    input  [7:0]  runs_done;
    input  [5:0]  tx_idx;                     // UART byte index 0..35

    output [8:0]  x;                          // to vga_adapter .x  (nX = 9 at 320x240)
    output [7:0]  y;                          // to vga_adapter .y  (nY = 8 at 320x240)
    output [8:0]  colour;                     // to vga_adapter .color (COLOR_DEPTH = 9)
    output        write;                      // to vga_adapter .write

    parameter REFRESH_DIV = 3_125_000;        // 50 MHz / 16 Hz
    localparam NFLD = 4'd11;                  // number of entries in the LAYOUT case below

    // 9-bit colours, {R[2:0], G[2:0], B[2:0]}. Keep in step with gen_vga_data.py.
    localparam [8:0] C_DIM   = 9'o334,        // grey-blue, ordinary text
                     C_WHITE = 9'o777,
                     C_BLUE  = 9'o257,        // nonce and header values
                     C_GREEN = 9'o164,        // leading zeros, found
                     C_AMBER = 9'o752,        // target marker, searching
                     C_BAR   = 9'o011,        // unlit bar segment
                     C_BLACK = 9'o000;

    // ---------------------------------------------------------------- refresh tick
    reg [21:0] div;
    wire       tick = (div == REFRESH_DIV - 1);
    always @(posedge clk)
        if (rst) div <= 22'd0;
        else     div <= tick ? 22'd0 : div + 1'b1;

    // ---------------------------------------------------------------- LAYOUT
    // Which cells get repainted. Must match LAYOUT in gen_vga_data.py.
    reg  [3:0] fld;
    reg  [4:0] f_row;
    reg  [5:0] f_c0, f_c1;
    always @(*)
        case (fld)
            4'd0:  begin f_row = 5'd0;  f_c0 = 6'd21; f_c1 = 6'd37; end  // state chips
            4'd1:  begin f_row = 5'd4;  f_c0 = 6'd1;  f_c1 = 6'd8;  end  // nonce
            4'd2:  begin f_row = 5'd7;  f_c0 = 6'd1;  f_c1 = 6'd32; end  // hash, first half
            4'd3:  begin f_row = 5'd8;  f_c0 = 6'd1;  f_c1 = 6'd32; end  // hash, second half
            4'd4:  begin f_row = 5'd10; f_c0 = 6'd20; f_c1 = 6'd26; end  // zero count / target
            4'd5:  begin f_row = 5'd11; f_c0 = 6'd1;  f_c1 = 6'd32; end  // zero-bit meter
            4'd6:  begin f_row = 5'd19; f_c0 = 6'd10; f_c1 = 6'd17; end  // header nonce
            4'd7:  begin f_row = 5'd21; f_c0 = 6'd10; f_c1 = 6'd17; end  // hashes tried
            4'd8:  begin f_row = 5'd22; f_c0 = 6'd11; f_c1 = 6'd12; end  // runs done
            4'd9:  begin f_row = 5'd25; f_c0 = 6'd1;  f_c1 = 6'd36; end  // UART bar
            default: begin f_row = 5'd27; f_c0 = 6'd10; f_c1 = 6'd28; end // banner
        endcase

    // ---------------------------------------------------------------- ROMs
    reg [7:0] scr_rom  [0:1199];              // which character sits in each cell
    reg [7:0] font_rom [0:1023];              // 128 characters x 8 rows
    initial begin
        $readmemh("screen.hex", scr_rom);
        $readmemh("font.hex",   font_rom);
    end

    reg  [5:0] col;
    wire [10:0] r11   = {6'd0, f_row};
    wire [10:0] caddr = (r11 << 5) + (r11 << 3) + {5'd0, col};   // f_row*40 + col

    reg  [7:0] scr_ch;
    always @(posedge clk) scr_ch <= scr_rom[caddr];

    // ---------------------------------------------------------------- what to draw in this cell
    function [7:0] hexch;                     // 0..15 -> '0'..'9','A'..'F'
        input [3:0] n;
        hexch = (n < 4'd10) ? (8'h30 + n) : (8'h37 + n);
    endfunction

    function [3:0] nib32;                     // digit i (0 = leftmost) of a 32-bit value
        input [31:0] v;
        input [2:0]  i;
        nib32 = v >> (28 - 4 * i);
    endfunction

    function [3:0] nib256;                    // digit i (0 = leftmost) of a 256-bit value
        input [255:0] v;
        input [5:0]   i;
        nib256 = v >> (252 - 4 * i);
    endfunction

    function [3:0] tens;                      // tens digit of 0..99
        input [6:0] v;
        tens = (v >= 7'd90) ? 4'd9 : (v >= 7'd80) ? 4'd8 : (v >= 7'd70) ? 4'd7 :
               (v >= 7'd60) ? 4'd6 : (v >= 7'd50) ? 4'd5 : (v >= 7'd40) ? 4'd4 :
               (v >= 7'd30) ? 4'd3 : (v >= 7'd20) ? 4'd2 : (v >= 7'd10) ? 4'd1 : 4'd0;
    endfunction

    wire [6:0] lz99 = (lz > 9'd99) ? 7'd99 : lz[6:0];
    wire [3:0] lz_t = tens(lz99);
    wire [6:0] lz_o = lz99 - {3'd0, lz_t} * 7'd10;
    wire [6:0] n99  = {2'd0, target_n};
    wire [3:0] n_t  = tens(n99);
    wire [6:0] n_o  = n99 - {3'd0, n_t} * 7'd10;

    wire [31:0] nonce_le = {nonce_shown[7:0], nonce_shown[15:8],
                            nonce_shown[23:16], nonce_shown[31:24]};
    wire [31:0] tries    = nonce_shown - start_nonce + 32'd1;

    wire found_s   = (state == 4'd9);
    wire sending   = (state == 4'd7) || (state == 4'd8);
    wire searching = (state <  4'd7);

    reg  [7:0] ch_n;                          // character for this cell
    reg  [8:0] fg_n, bg_n;                    // its foreground / background colour
    reg  [5:0] idx;                           // digit or bar-segment index inside the field

    always @(*) begin
        ch_n = scr_ch;
        fg_n = C_DIM;
        bg_n = C_BLACK;
        idx  = 6'd0;
        case (f_row)
            5'd0: begin                                        // state chips
                if      (col <= 6'd26) fg_n = searching ? C_AMBER : C_DIM;
                else if (col <= 6'd31) fg_n = sending   ? C_BLUE  : C_DIM;
                else if (found_s) begin fg_n = C_BLACK; bg_n = C_GREEN; end
            end
            5'd4: begin                                        // nonce
                idx  = col - 6'd1;
                ch_n = hexch(nib32(nonce_shown, idx[2:0]));
                fg_n = C_BLUE;
            end
            5'd7, 5'd8: begin                                  // hash, 32 digits per line
                idx  = (f_row == 5'd8) ? (col + 6'd31) : (col - 6'd1);
                ch_n = hexch(nib256(hash_shown, idx));
                fg_n = ({1'b0, idx} < lz[8:2]) ? C_GREEN : C_DIM;
            end
            5'd10: begin                                       // zero count / target
                fg_n = C_WHITE;
                if (col == 6'd20) ch_n = (lz_t == 4'd0) ? 8'h20 : hexch(lz_t);
                if (col == 6'd21) ch_n = hexch(lz_o[3:0]);
                if (col == 6'd25) begin ch_n = (n_t == 4'd0) ? 8'h20 : hexch(n_t); fg_n = C_AMBER; end
                if (col == 6'd26) begin ch_n = hexch(n_o[3:0]); fg_n = C_AMBER; end
            end
            5'd11: begin                                       // zero-bit meter
                idx  = col - 6'd1;
                ch_n = 8'h7F;
                fg_n = ({3'd0, idx} < lz) ? C_GREEN :
                       ((target_n != 5'd0) && (idx == {1'b0, target_n} - 6'd1)) ? C_AMBER : C_BAR;
            end
            5'd19: begin                                       // nonce as the header stores it
                idx  = col - 6'd10;
                ch_n = hexch(nib32(nonce_le, idx[2:0]));
                fg_n = C_BLUE;
            end
            5'd21: begin                                       // hashes tried
                idx  = col - 6'd10;
                ch_n = hexch(nib32(tries, idx[2:0]));
                fg_n = C_WHITE;
            end
            5'd22: begin                                       // runs done
                ch_n = (col == 6'd11) ? hexch(runs_done[7:4]) : hexch(runs_done[3:0]);
                fg_n = C_WHITE;
            end
            5'd25: begin                                       // UART progress bar
                idx  = col - 6'd1;
                ch_n = 8'h7F;
                fg_n = (found_s || (sending && (idx < tx_idx))) ? C_BLUE : C_BAR;
            end
            default: begin                                     // banner, blanked until found
                if (found_s) begin fg_n = C_BLACK; bg_n = C_GREEN; end
                else         ch_n = 8'h20;
            end
        endcase
    end

    // ---------------------------------------------------------------- drawing FSM
    localparam P_IDLE = 3'd0, P_LOAD = 3'd1, P_ADDR = 3'd2, P_CHAR = 3'd3, P_DRAW = 3'd4,
               P_NEXT = 3'd5;

    reg [2:0] ps;
    reg [2:0] px, py;                         // pixel inside the 8x8 cell
    reg [7:0] ch_r;                           // character code, held for the whole cell
    reg [8:0] fg_r, bg_r;                     // its colours, held likewise
    reg [7:0] frow;                           // one row of the glyph

    wire [9:0] faddr = {ch_r[6:0], py};
    wire [9:0] fnext = {ch_r[6:0], py + 3'd1};

    always @(posedge clk) begin
        if (rst) begin
            ps  <= P_IDLE;
            fld <= 4'd0;
            col <= 6'd0;
            px  <= 3'd0;
            py  <= 3'd0;
        end else case (ps)
            P_IDLE: if (tick) begin fld <= 4'd0; ps <= P_LOAD; end
            P_LOAD: begin                                      // f_c0 of the new field is ready
                col <= f_c0;
                ps  <= P_ADDR;
            end
            P_ADDR: ps <= P_CHAR;                              // scr_ch arrives at the next edge
            P_CHAR: begin                                      // scr_ch valid, so latch the cell
                ch_r <= ch_n;
                fg_r <= fg_n;
                bg_r <= bg_n;
                frow <= font_rom[{ch_n[6:0], 3'd0}];
                px   <= 3'd0;
                py   <= 3'd0;
                ps   <= P_DRAW;
            end
            P_DRAW: begin
                px <= px + 1'b1;
                if (px == 3'd7) begin                          // row done: fetch the next one
                    frow <= font_rom[fnext];
                    py   <= py + 1'b1;
                    if (py == 3'd7) ps <= P_NEXT;
                end
            end
            P_NEXT: begin
                if (col != f_c1) begin
                    col <= col + 1'b1;
                    ps  <= P_ADDR;
                end else if (fld == NFLD - 1) begin
                    ps  <= P_IDLE;
                end else begin
                    fld <= fld + 1'b1;
                    ps  <= P_LOAD;
                end
            end
            default: ps <= P_IDLE;
        endcase
    end

    // ---------------------------------------------------------------- pixel out
    assign write  = (ps == P_DRAW);
    assign x      = {col[5:0], px};                            // col*8 + px, col < 40
    assign y      = {f_row, py};                               // f_row*8 + py
    assign colour = frow[3'd7 - px] ? fg_r : bg_r;
endmodule
