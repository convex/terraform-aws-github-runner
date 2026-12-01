#!/usr/bin/env python3
# Installs rustup with the channel and targets named by a rust-toolchain file.
# Values from the file reach rustup-init as single argv elements, never as
# shell source.
import subprocess
import sys
import tomllib

with open(sys.argv[1], "rb") as f:
    toolchain = tomllib.load(f)["toolchain"]

args = [
    "-y",
    f"--default-toolchain={toolchain['channel']}",
    "--component=rustfmt",
    "--component=clippy",
]
args += [f"--target={target}" for target in toolchain.get("targets", [])]
rustup_init = subprocess.run(
    ["curl", "-sSf", "https://sh.rustup.rs"], check=True, stdout=subprocess.PIPE
).stdout
subprocess.run(["sh", "-s", "--", *args], input=rustup_init, check=True)
