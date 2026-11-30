# probe2 (review 2026-11-29, throwaway): ICMPv6 echo requests with many ids.
#   once TARGET FIRST COUNT RATE            each id once, RATE a second
#   hold TARGET FIRST COUNT PERIOD SECONDS  every id again each PERIOD s
import socket
import struct
import sys
import time

mode, target, first, count = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
sock = socket.socket(socket.AF_INET6, socket.SOCK_RAW, socket.IPPROTO_ICMPV6)


def send(ident):
    try:
        sock.sendto(struct.pack("!BBHHH", 128, 0, 0, ident & 0xFFFF, 1) + b"probe2", (target, 0))
    except OSError:
        pass


def sweep(rate):
    started = time.monotonic()
    for index in range(count):
        send(first + index)
        ahead = started + (index + 1) / rate - time.monotonic()
        if ahead > 0:
            time.sleep(ahead)


if mode == "once":
    sweep(float(sys.argv[5]))
    print(count)
else:
    period, seconds = float(sys.argv[5]), float(sys.argv[6])
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        began = time.monotonic()
        sweep(count / period)
        time.sleep(max(0.0, began + period - time.monotonic()))
