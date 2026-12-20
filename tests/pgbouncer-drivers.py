"""Exercise both SQLAlchemy drivers used by the services through a real transaction pool."""

import asyncio
import sys
from contextlib import AsyncExitStack

from sqlalchemy import URL, text
from sqlalchemy.ext.asyncio import create_async_engine


async def check(driver, port, password):
    url = URL.create(
        f"postgresql+{driver}", "ci_alpha_app", password, "127.0.0.1", port, "ci_alpha"
    )
    engine = create_async_engine(url, pool_size=10, max_overflow=0, hide_parameters=True)
    identity = text("SELECT pg_backend_pid(), current_user, CAST(:value AS integer)")
    try:
        # Keep the first client open when the second takes over its backend.
        async with engine.connect() as first, engine.connect() as second:
            async with first.begin():
                pid, user, value = (await first.execute(identity, {"value": 1})).one()
                assert (user, value) == ("ci_alpha_app", 1)
            async with second.begin():
                assert (await second.execute(identity, {"value": 2})).one() == (pid, user, 2)
            async with first.begin():
                assert (await first.execute(identity, {"value": 3})).one() == (pid, user, 3)

        async def open_waiting_client(started):
            started.set()
            async with engine.connect() as connection:
                async with connection.begin():
                    return (await connection.execute(identity, {"value": 9})).one()

        async with AsyncExitStack() as stack:
            holders = [await stack.enter_async_context(engine.connect()) for _ in range(8)]
            transactions = [await holder.begin() for holder in holders]
            pids = {(await holder.execute(identity, {"value": 8})).one()[0] for holder in holders}
            assert len(pids) == 8
            started = asyncio.Event()
            async with asyncio.TaskGroup() as group:
                waiting = group.create_task(open_waiting_client(started))
                await asyncio.wait_for(started.wait(), timeout=5)
                await asyncio.sleep(0.25)
                assert not waiting.done(), "a ninth transaction bypassed the pool cap"
                await transactions[0].commit()
                assert (await waiting)[0] in pids
    finally:
        await engine.dispose()


async def main(port, password):
    async with asyncio.timeout(30):
        for driver in ("asyncpg", "psycopg"):
            await check(driver, port, password)
            print(f"{driver}: backend reuse and pool limit passed")


if __name__ == "__main__":
    asyncio.run(main(int(sys.argv[1]), sys.stdin.readline().rstrip("\n")))
