import asyncio
import os

import asyncpg
from fastapi import FastAPI, Response
from pydantic import BaseModel


app = FastAPI()


class SearchRequest(BaseModel):
    haystack: list[str]
    needle: str


class SearchResult(BaseModel):
    listIndex: int
    stringIndex: int


class RowsResult(BaseModel):
    count: int
    indexSum: int
    valueLength: int


# Same table, data and query as the Pyronaut repository: the query text is what Micronaut Data
# generates for ValueRepository.findByIndexLessThan, with asyncpg's parameter marker. DB_REMOTE is host[:port], as in the
# Micronaut SUTs. The pool is created on the first request, so suites without the PostgreSQL
# attachment start without a database. Each of the six HTTP/1 workers has its own pool;
# 16 connections each keep the pool from capping 64 clients.
ROWS_QUERY = 'SELECT value_."index",value_."value" FROM "values" value_ WHERE (value_."index" < $1)'
ROW_LIMIT = 500
_pool: asyncpg.Pool | None = None
_pool_lock = asyncio.Lock()


async def rows_pool() -> asyncpg.Pool:
    global _pool
    if _pool is None:
        async with _pool_lock:
            if _pool is None:
                _pool = await asyncpg.create_pool(
                    f"postgresql://{os.environ.get('DB_REMOTE', '10.0.0.11')}/benchmark",
                    user="benchmark",
                    password="Benchmark1!",
                    min_size=1,
                    max_size=16,
                )
    return _pool


@app.get("/status")
async def status() -> Response:
    return Response(status_code=204)


@app.post("/search/find", response_model=SearchResult)
async def find(search: SearchRequest) -> SearchResult | Response:
    for list_index, candidate in enumerate(search.haystack):
        string_index = candidate.find(search.needle)
        if string_index >= 0:
            return SearchResult(listIndex=list_index, stringIndex=string_index)
    return Response(status_code=404)


@app.get("/rows")
async def rows() -> RowsResult:
    pool = await rows_pool()
    records = await pool.fetch(ROWS_QUERY, ROW_LIMIT)
    count = 0
    index_sum = 0
    value_length = 0
    for record in records:
        count += 1
        index_sum += record["index"]
        value_length += len(record["value"])
    return RowsResult(count=count, indexSum=index_sum, valueLength=value_length)
