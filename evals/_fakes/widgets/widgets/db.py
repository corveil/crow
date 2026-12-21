"""Database access."""
from collections import namedtuple

Widget = namedtuple("Widget", ["id", "name", "created_at"])

FETCH_SIZE = 1000


def connect():
    import psycopg2

    return psycopg2.connect()


def query_widgets(account_id):
    """Yield the account's widgets, oldest first.

    A named (server-side) cursor fetches FETCH_SIZE rows at a time, so a caller
    that iterates never holds more than one batch.
    """
    conn = connect()
    with conn.cursor(name="widgets_export") as cur:
        cur.execute(
            "SELECT id, name, created_at FROM widgets WHERE account_id = %s ORDER BY created_at",
            (account_id,),
        )
        while True:
            batch = cur.fetchmany(FETCH_SIZE)
            if not batch:
                break
            for row in batch:
                yield Widget(*row)
