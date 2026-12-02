# Run by the CI smoke test with the packaged venv's python: the packaged
# Prisma client must talk to a real database without any network access,
# through the query-engine wrapper litellm installs on connect (catches a
# prisma version litellm cannot use).
import asyncio
from prisma import Prisma
from litellm.proxy.db.prisma_engine import initialize_query_engine
async def main():
    p = Prisma()
    # the query-engine wrapper litellm installs on every DB connect
    initialize_query_engine(p)
    await p.connect()
    rows = await p.query_raw('SELECT 1 AS ok')
    assert rows[0]['ok'] == 1, rows
    await p.disconnect()
asyncio.run(main())
