#!/usr/bin/env python3
"""Says from outside whether a mainnet seed is in order. Reads only.

  check-seed.py seed-1                 as clients see it, by name and by address, certificate verified
  check-seed.py seed-1 --at 192.0.2.1  a host that does not have the seed's address yet, certificate not looked at

Ends in OK (exit code 0) when Core is within 6 blocks and Platform within 10 of two public explorers.
Needs Python 3 and curl with HTTP/2.
"""
import argparse
import json
import re
import socket
import subprocess
import sys
import urllib.request

INSIGHT = 'https://insight.dash.org/insight-api/status?q=getInfo'
EXPLORER = 'https://platform-explorer.pshenmic.dev/status'
# As in README.md; the names must resolve to these.
ADDRESSES = {'seed-1': '34.211.174.194', 'seed-2': '3.76.148.150', 'seed-3': '3.0.60.103'}


def varint(raw, at):
    value = shift = 0
    while True:
        value |= (raw[at] & 127) << shift
        shift += 7
        at += 1
        if raw[at - 1] < 128:
            return value, at


def fields(raw):
    """A protobuf message as {number: value}; the last one counts."""
    found, at = {}, 0
    while at < len(raw):
        key, at = varint(raw, at)
        kind = key & 7
        if kind == 0:
            found[key >> 3], at = varint(raw, at)
            continue
        if kind == 2:
            size, at = varint(raw, at)
        else:
            size = {1: 8, 5: 4}[kind]
        found[key >> 3], at = raw[at:at + size], at + size
    return found


def call(address, method, body=b'', extra=()):
    """One unary gRPC call through curl, which also verifies the certificate for `address`."""
    done = subprocess.run(
        ['curl', '-sS', '--fail', '--http2', '-m', '20', '-D', '/dev/stderr', *extra, '--data-binary', '@-',
         '-H', 'content-type: application/grpc', '-H', 'te: trailers', f'https://{address}/org.dash.platform.dapi.v0.{method}'],
        input=b'\0' + len(body).to_bytes(4, 'big') + body, capture_output=True)
    heads, raw = done.stderr.decode(errors='replace'), done.stdout
    states = re.findall(r'^grpc-status:\s*(\d+)\s*$', heads, re.M | re.I)
    # One uncompressed message, as long as it says it is.
    whole = len(raw) > 5 and raw[0] == 0 and int.from_bytes(raw[1:5], 'big') == len(raw) - 5
    if done.returncode or not states or set(states) != {'0'} or not whole:
        sys.exit(f'{address} {method}: no good answer\n{heads.strip()[-300:]}\nNOT OK')
    return fields(raw[5:])


def get(url):
    request = urllib.request.Request(url, headers={'User-Agent': 'Mozilla/5.0 check-seed'})
    with urllib.request.urlopen(request, timeout=20) as answer:
        return json.load(answer)


def main():
    options = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    options.add_argument('seed', choices=['seed-1', 'seed-2', 'seed-3'])
    options.add_argument('--at', metavar='ADDRESS')
    asked = options.parse_args()
    name = f'{asked.seed}.mainnet.networks.dash.org'
    address, extra = (asked.at, ['-k']) if asked.at else (ADDRESSES[asked.seed], [])

    heights = []
    if not asked.at:
        found = socket.gethostbyname(name)
        if found != address:
            sys.exit(f'{name} resolves to {found}, not to {address}\nNOT OK')
        heights.append(call(name, 'Core/getBestBlockHeight').get(1, 0))
    core = call(address, 'Core/getBlockchainStatus', extra=extra)
    # GetStatusRequest{v0{}}; the answer's v0 has version (1) and chain (3), whose latest_block_height is 4.
    status = fields(call(address, 'Platform/getStatus', b'\x0a\x00', extra)[1])
    versions = fields(fields(status[1])[1])
    heights.append(fields(core[5]).get(2, 0))
    platform = fields(status.get(3, b'')).get(4, 0)
    tip, platform_tip = get(INSIGHT)['info']['blocks'], get(EXPLORER)['tenderdash']['block']['height']

    print(f'{name} at {address}' + ('' if asked.at else ', certificate trusted for both'))
    print(f'Core {fields(core[1])[3].decode()} {min(heights)}, tip {tip}')
    print('Platform ' + ' '.join(f'{part} {versions.get(number, b"none").decode()}' for number, part in
                                 ((1, 'DAPI'), (2, 'Drive'), (3, 'Tenderdash'))) + f' {platform}, tip {platform_tip}')
    good = all(abs(tip - height) <= 6 for height in heights) and abs(platform_tip - platform) <= 10
    print('OK' if good else 'NOT OK: not at the tip')
    return 0 if good else 1


if __name__ == '__main__':
    sys.exit(main())
