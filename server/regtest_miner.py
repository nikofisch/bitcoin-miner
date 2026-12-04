"""Send Bitcoin Core regtest jobs to the FPGA and submit solved blocks."""

import argparse    
import hashlib   
import json        
import subprocess  
import time         
import serial 


def sha256d(data):
    # return double hash in bytes
    return hashlib.sha256(hashlib.sha256(data).digest()).digest()


def compact_size(value):
    # Compact into fewers bytes 3
    if value < 253:
        return bytes([value])
    if value <= 0xffff:
        return b"\xfd" + value.to_bytes(2, "little")
    return b"\xfe" + value.to_bytes(4, "little")


def coinbase_transaction(height, value, payout_script):

    # Hardcoded numbers + offset
    if 1 <= height <= 16:
        # Bitcoin Script has single-byte instructions for the numbers 1 to 16.
        height_push = bytes([0x50 + height])
    else:
        # Encode the block height
        encoded_height = height.to_bytes(
            (height.bit_length() + 8) // 8, "little"
        )
        # block count + block
        height_push = bytes([len(encoded_height)]) + encoded_height

    # Two-byte input minimum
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



    # Loop through all transactions in count the fees
    fees = sum(tx["fee"] for tx in template["transactions"])



    # Coinbase transaction is how it pays itself pretty useless but needed
    coinbase = coinbase_transaction(
        template["height"],
        template["coinbasevalue"] - fees,
        payout_script,
    )

    # Build actual bitcoin bytes
    header_prefix = (
        (template["version"] & 0xffffffff).to_bytes(4, "little")  # 4 bytes.
        + bytes.fromhex(template["previousblockhash"])[::-1]    # 32 bytes.
        + sha256d(coinbase)                                    # 32-byte Merkle root.
        + template["curtime"].to_bytes(4, "little")             # 4-byte timestamp.
        + int(template["bits"], 16).to_bytes(4, "little")        # 4-byte nBits field.
    )


  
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
    # PC -> FPGA 
    # The packet is the 76-byte header prefix followed by a 32-byte target.
    packet = header_prefix + target.to_bytes(32, "big")
    if port.write(packet) != len(packet):
        raise OSError("Incomplete UART job write")
    port.flush()

    # FPGA -> PC
    # The reply is a 4-byte nonce followed by a 32-byte hash.
    report = read_exact(port, 36, timeout)

    # Calculate the full header
    # big is because thats how it sends it
    # little cuz thats how bitcoin expects
    nonce = int.from_bytes(report[:4], "big")
    header = header_prefix + nonce.to_bytes(4, "little")

    # Double sha256 algorithim
    block_hash = sha256d(header)[::-1]

    # Make sure both match
    if block_hash != report[4:]:
        raise ValueError("FPGA hash differs from Python's double SHA-256")
    if int.from_bytes(block_hash, "big") > target:
        raise ValueError("FPGA result does not meet the target")



    # return everything
    return header, nonce, block_hash




def rpc(cli, method, *params):
    # Run command bitcoin-cli -regtest getblockchaininfo
    # "method" is getblockchaininfo
    # "cli" puts both items into the command list
    output = subprocess.check_output([*cli, method, *params], text=True)

    # Return the output
    if method == "submitblock":
        return output.strip() or None
    return json.loads(output)



def main():

    # Understand the stuff after you type filename
    parser = argparse.ArgumentParser(description=__doc__)

    # Expect a port for UART
    parser.add_argument("port", help="UART port, e.g. /dev/ttyUSB0 or COM5")


    # Expect a address for where mining rewards should go 
    parser.add_argument("--address", required=True, help="Regtest payout address")

    # How many new blocks should be mined
    parser.add_argument("--blocks", type=int, default=1)


    # Expect baud rate
    parser.add_argument("--baud", type=int, default=115200)


    # Expect how many seconds for the FPGA's reply per job
    parser.add_argument("--timeout", type=float, default=15.0)

    # Python starts bitcoin-cli to talk to Bitcoin Core Node
    parser.add_argument("--bitcoin-cli", default="bitcoin-cli")

    # Point to Bitcoin Core data folder
    parser.add_argument("--datadir")


    # How many leading hex zeroes bits the FPGA's winning hash needs
    parser.add_argument(
        "--zero-bits",
        type=int,
        default=16,
        help="Require this many leading zero bits (default: 16)",
    )



    # Read the commands we passed
    args = parser.parse_args()




    # Check for errors
    if args.blocks < 1 or args.timeout <= 0:
        parser.error("--blocks and --timeout must be positive")
    if args.zero_bits < 0 or args.zero_bits > 256:
        parser.error("--zero-bits must be between 0 and 256")

    # This builds the biggest hash the demo allows
    demo_target = (1 << (256 - args.zero_bits)) - 1




    # Beginning of bitcoin core commands
    cli = [args.bitcoin_cli, "-regtest"]

    # Add a custom data folder if one was provided
    if args.datadir:
        cli.append(f"-datadir={args.datadir}")



    try:


        # Check if its not on regtest (built in mode to test your private blockchain)
        if rpc(cli, "getblockchaininfo")["chain"] != "regtest":
            raise ValueError("The node must be running on regtest")

        # The address is what you pass on the command line
        payout = rpc(cli, "validateaddress", args.address)


        # Check if address is invalid
        if not payout["isvalid"]:
            raise ValueError("Invalid regtest payout address")

        # Convert to the payout scripts from hex to bytes
        payout_script = bytes.fromhex(payout["scriptPubKey"])

        # Open communication with FPGA
        with serial.Serial(args.port, args.baud, timeout=0.1, write_timeout=2) as port:

            # Old bytes waiting to be read by computer
            port.reset_input_buffer()

            # Loop for the number of blocks
            for i in range(args.blocks):


                # Information to build the next block
                template = rpc(cli, "getblocktemplate", '{"rules":["segwit"]}')


                prefix, network_target, coinbase = make_job(template, payout_script)

                # A smaller target is stricter
                target = min(network_target, demo_target)


                # Send job to FPGA
                print(f"Sending regtest job at height {template['height']}", flush=True)
                header, nonce, block_hash = solve(port, prefix, target, args.timeout)

                # A full block contains its header, a transaction count, and the transactions, Here the one transaction is the coinbase.
                block = header + b"\x01" + coinbase

                # Submit block to blockchain
                rejection = rpc(cli, "submitblock", block.hex())

                # If rejected
                if rejection is not None:
                    raise ValueError(f"Bitcoin Core rejected the block: {rejection}")

                # Only prints if the block is excappted 
                print(f"Accepted nonce 0x{nonce:08x}, block {block_hash.hex()}")

    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        # Print the error and exit with status 1 so the shell sees a failure.
        parser.exit(1, f"Error: {error}\n")


if __name__ == "__main__":
    main()