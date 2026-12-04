#!/usr/bin/env python3
# /// script
# requires-python = ">=3.11"
# dependencies = ["pika==1.3.2"]
# ///
"""Client round trip against a real node (L3, run by a human): publish as userA, consume as userB.

  USERA_PASSWORD=... USERB_PASSWORD=... uv run scripts/client-roundtrip.py [--host 127.0.0.1]

From outside the VPC, open the AMQP port forward first (terraform output
amqp_port_forward_command) and use the default host. From a client inside client_cidrs, pass
--host <terraform output private_ip>. pika is pinned in the inline metadata above, and uv
installs it into a throw-away environment; nothing is added to the project.

It publishes ONE uniquely-tagged message with routing key orders.<id>.paid (publisher confirms,
mandatory: an unroutable message is an error) and expects it in BOTH orders.audit (orders.#) and
orders.billing (orders.*.paid). Other messages in those queues are left alone (requeued).
Passwords come from the environment only, never from argv; nothing secret is printed.
Exit: 0 round trip OK, 1 a check failed, 2 usage or connection error.
"""

from __future__ import annotations

import argparse
import os
import sys
import time
import uuid
from typing import Any

import pika
from pika.exceptions import AMQPError

VHOST = "demo"
EXCHANGE = "orders.events"
QUEUES = ("orders.audit", "orders.billing")


def connect(host: str, port: int, user: str) -> Any:
    password = os.environ.get(f"{user.upper()}_PASSWORD")
    if not password:
        raise SystemExit(f"usage: set {user.upper()}_PASSWORD in the environment")
    params = pika.ConnectionParameters(
        host,
        port,
        VHOST,
        pika.PlainCredentials(user, password),
        socket_timeout=10,
        blocked_connection_timeout=30,  # a disk or memory alarm must fail, not hang (L2 lesson)
        connection_attempts=2,
    )
    return pika.BlockingConnection(params)


def find(channel: Any, queue: str, marker: str, timeout: float) -> bool:
    """Take our message out of the queue; requeue anything else we see."""
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        method, props, _body = channel.basic_get(queue, auto_ack=False)
        if method is None:
            time.sleep(0.5)
            continue
        if props is not None and props.message_id == marker:
            channel.basic_ack(method.delivery_tag)
            return True
        channel.basic_nack(method.delivery_tag, requeue=True)
    return False


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0], allow_abbrev=False)
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--port", type=int, default=5672)
    ap.add_argument("--timeout", type=float, default=15.0, help="seconds to wait per queue")
    args = ap.parse_args(argv)

    marker = f"roundtrip-{uuid.uuid4()}"
    key = f"orders.{marker}.paid"
    try:
        pub = connect(args.host, args.port, "userA")
        ch = pub.channel()
        ch.confirm_delivery()
        props = pika.BasicProperties(message_id=marker, delivery_mode=2, content_type="text/plain")
        ch.basic_publish(EXCHANGE, key, b"client round trip", props, mandatory=True)
        pub.close()
        print(f"ok   userA published {key} (confirmed, routed)")

        sub = connect(args.host, args.port, "userB")
        ch = sub.channel()
        failures = [q for q in QUEUES if not find(ch, q, marker, args.timeout)]
        sub.close()
    except AMQPError as exc:
        print(f"FAIL AMQP: {type(exc).__name__}: {exc}", file=sys.stderr)
        return 2
    for q in QUEUES:
        print(f"{'FAIL' if q in failures else 'ok  '} userB consumed it from {q}")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
