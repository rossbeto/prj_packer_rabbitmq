"""AMQP checks of the demo permissions on the first-booted node (pika; run by 30-first-boot.sh).

userA (publisher): configure ^$, write ^orders\\.events$, read ^$
userB (consumer):  configure ^$, write ^$, read ^orders\\.(audit|billing)$

Proves least privilege from the client's side, and answers U-V29 (passive declares with
configure ^$). The dead-lettering of the expired message is checked by the caller (the admin
CLI: neither user may read orders.dead-letter). Passwords come from the environment; only
results are printed.
"""

import faulthandler
import os
import sys

import pika
from pika.exceptions import ChannelClosedByBroker

VHOST = "demo"
FAILURES: list[str] = []


def connect(user: str) -> pika.BlockingConnection:
    creds = pika.PlainCredentials(user, os.environ[f"{user.upper()}_PASSWORD"])
    params = pika.ConnectionParameters(
        "127.0.0.1", 5672, VHOST, creds, socket_timeout=10, blocked_connection_timeout=30
    )
    return pika.BlockingConnection(params)


def check(name: str, ok: bool, detail: str = "") -> None:
    print(f"amqp: {'OK  ' if ok else 'FAIL'} {name}{': ' + detail if detail and not ok else ''}")
    if not ok:
        FAILURES.append(name)


def refused(conn: pika.BlockingConnection, action: str) -> bool:
    """True if the broker closes the channel with 403 ACCESS_REFUSED for this action."""
    ch = conn.channel()
    ch.confirm_delivery()
    try:
        if action == "declare-exchange":
            ch.exchange_declare("orders.new", "topic", durable=True)
        elif action == "declare-queue":
            ch.queue_declare("orders.new", durable=True)
        elif action == "publish-events":
            ch.basic_publish("orders.events", "orders.x", b"no")
        elif action == "get-audit":
            ch.basic_get("orders.audit")
        else:
            raise ValueError(action)
    except ChannelClosedByBroker as exc:
        return exc.reply_code == 403
    ch.close()
    return False


def main() -> int:
    # A hang must fail the scenario with a traceback, not stall the run (found in L2).
    faulthandler.dump_traceback_later(120, exit=True)
    a = connect("userA")
    # U-V29: a passive declare is an existence check and needs no configure permission.
    ch = a.channel()
    try:
        ch.exchange_declare("orders.events", passive=True)
        check("userA passive exchange_declare orders.events (configure ^$)", True)
    except ChannelClosedByBroker as exc:
        check("userA passive exchange_declare orders.events (configure ^$)", False, str(exc))
        ch = a.channel()
    ch.confirm_delivery()
    persistent = pika.BasicProperties(delivery_mode=2)
    ch.basic_publish("orders.events", "orders.42.paid", b"paid-42", persistent, mandatory=True)
    # Routed to orders.audit only (orders.#), expires at once and is dead-lettered (orders.dlx).
    ch.basic_publish(
        "orders.events", "orders.43.created", b"exp-43", pika.BasicProperties(expiration="1"), mandatory=True
    )
    check("userA publishes to orders.events (confirmed, routed)", True)
    check("userA may not declare an exchange", refused(a, "declare-exchange"))
    check("userA may not declare a queue", refused(a, "declare-queue"))
    check("userA may not read orders.audit", refused(a, "get-audit"))
    a.close()

    b = connect("userB")
    check("userB may not publish to orders.events", refused(b, "publish-events"))
    ch = b.channel()
    got = {}
    for queue in ("orders.audit", "orders.billing"):
        _, _, body = ch.basic_get(queue, auto_ack=True)
        got[queue] = body
    check("orders.42.paid reached orders.audit (orders.#)", got["orders.audit"] == b"paid-42", repr(got))
    billing_ok = got["orders.billing"] == b"paid-42"
    check("orders.42.paid reached orders.billing (orders.*.paid)", billing_ok, repr(got))
    _, _, extra = ch.basic_get("orders.billing", auto_ack=True)
    check("orders.43.created did not reach orders.billing", extra is None, repr(extra))
    b.close()

    print(f"amqp: {len(FAILURES)} failure(s)")
    return 1 if FAILURES else 0


if __name__ == "__main__":
    sys.exit(main())
