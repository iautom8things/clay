"""Removes a Codex thread's rows from the databases in CODEX_HOME.

Usage: forget_thread.py <CODEX_HOME> <thread id>

Codex 0.160 keeps a thread's items in thread_history_1.sqlite and a row for
it in state_5.sqlite's `threads`; its other databases name threads too. In
each, every table with a thread_id column loses the thread's rows, and
`threads` its row. A database that lost any is vacuumed, so the file
shrinks. The agent can write CODEX_HOME: only regular files are opened, and
one that isn't a database is passed over.
"""

import sqlite3
import sys
from pathlib import Path


def quoted(name):
    return '"' + name.replace('"', '""') + '"'


def forget(database, thread):
    connection = sqlite3.connect(database, timeout=5, isolation_level=None)
    try:
        connection.execute("begin immediate")
        deleted = 0
        tables = [name for (name,) in connection.execute(
            "select name from sqlite_master where type = 'table'")]
        for table in tables:
            columns = {row[1] for row in connection.execute(f"pragma table_info({quoted(table)})")}
            keys = ["thread_id"] + (["id"] if table == "threads" else [])
            for key in keys:
                if key in columns:
                    deleted += connection.execute(
                        f"delete from {quoted(table)} where {quoted(key)} = ?", (thread,)).rowcount
        connection.execute("commit")
        if deleted:
            connection.execute("vacuum")
    finally:
        connection.close()


def main(home, thread):
    failed = False
    for database in sorted(Path(home).glob("*.sqlite")):
        if database.is_symlink() or not database.is_file():
            continue
        try:
            forget(database, thread)
        except sqlite3.Error as error:
            print(f"{database.name}: {error}")
            failed = True
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main(*sys.argv[1:]))
