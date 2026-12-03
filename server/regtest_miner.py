"""Send Bitcoin Core regtest jobs to the FPGA and submit solved blocks."""

import argparse     # Read command-line options like --blocks and --zero-bits.
import hashlib      # Recalculate the FPGA's hash in Python to check its result.
import json         # Decode replies from Bitcoin Core.
import subprocess   # Run bitcoin-cli from Python.
import time         # Measure how long we've waited for the FPGA.


def sha256d(data):
    # Hash the input, then hash the raw 32-byte result a second time.
    # .digest() gives bytes, which are what the second SHA-256 takes as input.
    return hashlib.sha256(hashlib.sha256(data).digest()).digest()


def compact_size(value):
    # Bitcoin uses CompactSize to encode counts and lengths.
    # Values below 253 fit in one byte. For larger values, the first byte
    # tells Bitcoin how many little-endian bytes to read next.
    if value < 253:
        return bytes([value])
    if value <= 0xffff:
        return b"\xfd" + value.to_bytes(2, "little")
    return b"\xfe" + value.to_bytes(4, "little")


def coinbase_transaction(height, value, payout_script):
    # The coinbase is the first transaction in the block.
    # It creates the mining reward and pays it to the wallet's payout script.
    # Its input script starts with the height of the block we're building.
    if 1 <= height <= 16:
        # Bitcoin Script has single-byte instructions for the numbers 1 to 16.
        height_push = bytes([0x50 + height])
    else:
        # Encode larger heights as little-endian bytes. The size formula
        # leaves room for a sign bit so the height is interpreted as positive.
        encoded_height = height.to_bytes(
            (height.bit_length() + 8) // 8, "little"
        )
        # The first byte tells Bitcoin Script how many height bytes follow.
        height_push = bytes([len(encoded_height)]) + encoded_height

    # Append OP_0 to meet the two-byte minimum for a coinbase input script.
    script_sig = height_push + b"\x00"

    # Concatenate each field in the order Bitcoin Core expects.
    return (
        (1).to_bytes(4, "little")           # Transaction version.
        + b"\x01"                         # One input.
        + bytes(32)                       # Coinbase has a null previous hash.
        + bytes.fromhex("ffffffff")        # Coinbase's special output index.
        + compact_size(len(script_sig))    # Length of the input script.
        + script_sig                      # Input script containing the height.
        + bytes.fromhex("ffffffff")        # Input sequence.
        + b"\x01"                         # One output.
        + value.to_bytes(8, "little")      # Reward amount in satoshis.
        + compact_size(len(payout_script)) # Length of the payout script.
        + payout_script                   # Script that pays the wallet.
        + bytes(4)                        # Zero locktime.
    )


def make_job(template, payout_script):
    # Bitcoin Core's template can include pending transactions and their fees.
    # This demo builds a block with only the coinbase, so subtract those fees.
    fees = sum(tx["fee"] for tx in template["transactions"])
    coinbase = coinbase_transaction(
        template["height"],
        template["coinbasevalue"] - fees,
        payout_script,
    )

    # A block header is 80 bytes. Build the first 76 here and leave the
    # final four bytes for the nonce that the FPGA will search for.
    header_prefix = (
        (template["version"] & 0xffffffff).to_bytes(4, "little")  # 4 bytes.
        + bytes.fromhex(template["previousblockhash"])[::-1]    # 32 bytes.
        + sha256d(coinbase)                                    # 32-byte Merkle root.
        + template["curtime"].to_bytes(4, "little")             # 4-byte timestamp.
        + int(template["bits"], 16).to_bytes(4, "little")        # 4-byte nBits field.
    )
    # The previous block hash arrives in display order, so reverse the bytes
    # for the header. With one transaction, its raw hash is the Merkle root.

    return header_prefix, int(template["target"], 16), coinbase


def read_exact(port, size, timeout):
    # A serial read may return only part of the reply. Accumulate bytes
    # until we have the full response or the overall deadline expires.
    received = bytearray()
    deadline = time.monotonic() + timeout

    while len(received) < size:
        if time.monotonic() >= deadline:
            raise TimeoutError(f"Received {len(received)} of {size} reply bytes")
        received.extend(port.read(size - len(received)))

    return bytes(received)


def solve(port, header_prefix, target, timeout):
    # PC -> FPGA. Send one 108-byte job over UART.
    # The packet is the 76-byte header prefix followed by a 32-byte target.
    packet = header_prefix + target.to_bytes(32, "big")
    if port.write(packet) != len(packet):
        raise OSError("Incomplete UART job write")
    port.flush()

    # The FPGA tries different nonces and compares each hash to the target.
    # FPGA -> PC. The reply is a 4-byte nonce followed by a 32-byte hash.
    report = read_exact(port, 36, timeout)

    # The UART reply sends the nonce big-endian. Read it as an integer
    # and then write it little-endian for the Bitcoin block header.
    nonce = int.from_bytes(report[:4], "big")
    header = header_prefix + nonce.to_bytes(4, "little")

    # Independently hash the completed 80-byte header on the PC.
    # Reverse the resulting bytes to match the FPGA's Bitcoin display order.
    block_hash = sha256d(header)[::-1]

    # Check that both devices got the same hash and that it meets our target.
    if block_hash != report[4:]:
        raise ValueError("FPGA hash differs from Python's double SHA-256")
    if int.from_bytes(block_hash, "big") > target:
        raise ValueError("FPGA result does not meet the target")

    return header, nonce, block_hash


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("port", help="UART port, e.g. /dev/ttyUSB0 or COM5")
    parser.add_argument("--address", required=True, help="Regtest payout address")
    parser.add_argument("--blocks", type=int, default=1)
    parser.add_argument("--baud", type=int, default=115200)
    parser.add_argument("--timeout", type=float, default=15.0)
    parser.add_argument("--bitcoin-cli", default="bitcoin-cli")
    parser.add_argument("--datadir")
    parser.add_argument(
        "--zero-bits",
        type=int,
        default=16,
        help="Require this many leading zero bits (default: 16)",
    )
    args = parser.parse_args()

    if args.blocks < 1 or args.timeout <= 0:
        parser.error("--blocks and --timeout must be positive")
    if not 0 <= args.zero_bits <= 256:
        parser.error("--zero-bits must be between 0 and 256")

    # This is the largest hash allowed by the requested number of zero bits.
    # For 24 zero bits, the top 24 bits must be 0 and the other 232 can vary.
    # Since each hex digit represents four bits, that means six hex zeros.
    demo_target = (1 << (256 - args.zero_bits)) - 1

    # Every Bitcoin Core command goes to the local regtest chain.
    cli = [args.bitcoin_cli, "-regtest"]
    if args.datadir:
        cli.append(f"-datadir={args.datadir}")

    def rpc(method, *params):
        # Run a command like `bitcoin-cli -regtest getblockchaininfo`
        # and turn its JSON reply into Python data.
        output = subprocess.check_output([*cli, method, *params], text=True)

        # bitcoin-cli prints nothing on a successful submitblock call.
        # A nonempty reply gives the reason Bitcoin Core rejected the block.
        if method == "submitblock":
            return output.strip() or None
        return json.loads(output)

    import serial  # Provided by the pyserial package.

    try:
        if rpc("getblockchaininfo")["chain"] != "regtest":
            raise ValueError("The node must be running on regtest")

        # The address is what you pass on the command line. Bitcoin Core
        # gives us the actual script bytes to put into the coinbase output.
        payout = rpc("validateaddress", args.address)
        if not payout["isvalid"]:
            raise ValueError("Invalid regtest payout address")
        payout_script = bytes.fromhex(payout["scriptPubKey"])

        # Open the UART once for the whole run. Each read can wait 0.1 s,
        # while read_exact() enforces the longer per-job --timeout.
        with serial.Serial(
            args.port, args.baud, timeout=0.1, write_timeout=2
        ) as port:
            port.reset_input_buffer()

            for _ in range(args.blocks):
                # Get a new template each time so the next block points
                # to the tip of the chain after the previous submission.
                template = rpc("getblocktemplate", '{"rules":["segwit"]}')
                prefix, network_target, coinbase = make_job(template, payout_script)

                # A smaller target is stricter. Send the stricter target to
                # the FPGA while keeping Bitcoin Core's nBits in the header.
                target = min(network_target, demo_target)

                print(f"Sending regtest job at height {template['height']}", flush=True)
                header, nonce, block_hash = solve(port, prefix, target, args.timeout)

                # A full block contains its header, a transaction count,
                # and the transactions. Here the one transaction is the coinbase.
                block = header + b"\x01" + coinbase
                rejection = rpc("submitblock", block.hex())
                if rejection is not None:
                    raise ValueError(f"Bitcoin Core rejected the block: {rejection}")

                # This message only prints after Bitcoin Core accepts the block.
                print(f"Accepted nonce 0x{nonce:08x}, block {block_hash.hex()}")

    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        # Print the error and exit with status 1 so the shell sees a failure.
        parser.exit(1, f"Error: {error}\n")


if __name__ == "__main__":
    main()