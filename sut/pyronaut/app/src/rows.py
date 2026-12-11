from dataclasses import dataclass
from typing import Annotated

from micronaut.context.annotation import Requires
from micronaut.data.annotation import Id, MappedEntity
from micronaut.data.jdbc.annotation import JdbcRepository
from micronaut.data.model.query.builder.sql import Dialect
from micronaut.data.repository import CrudRepository
from micronaut.http.annotation import Controller, Get
from micronaut.serde.annotation import Serdeable

# Rows are read from the PostgreSQL attachment's `values` table, which holds indexes 0..1023,
# each with a 36-character UUID string. The datasource is configured in the `rows` environment.
ROW_LIMIT = 500


@dataclass
@MappedEntity("values")
class Value:
    index: Annotated[int, Id]
    value: str


@JdbcRepository(dialect=Dialect.POSTGRES)
class ValueRepository(CrudRepository[Value, int]):
    def findByIndexLessThan(self, index: int) -> list[Value]: ...


@Serdeable
@dataclass(frozen=True, slots=True)
class RowsResult:
    count: int
    indexSum: int
    valueLength: int


@Requires(env="rows")
@Controller
class RowsController:
    def __init__(self, repository: ValueRepository):
        self.repository = repository

    @Get("/rows")
    def rows(self) -> RowsResult:
        count = 0
        index_sum = 0
        value_length = 0
        for row in self.repository.findByIndexLessThan(ROW_LIMIT):
            count += 1
            index_sum += row.index
            value_length += len(row.value)
        return RowsResult(count, index_sum, value_length)
