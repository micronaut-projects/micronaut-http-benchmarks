{ ... }:
{
  imports = [ ./common.nix ./jvm-defaults.nix ];

  # Each request fetches 500 rows from the PostgreSQL attachment's `values` table and reads two attributes
  # of every row in Python, returning only their count and sums. This measures reading rows in Python,
  # not serializing them. The rows exist before the benchmark: PostgresqlAttachment inserts indexes 0..1023,
  # each with a 36-character UUID string.
  benchmark.suite = {
    attachments = [ "postgresql" ];
    documents = [{
      name = "rows-500";
      method = "GET";
      uri = "/rows";
      responseBody = ''{"count":500,"indexSum":124750,"valueLength":18000}'';
    }];
    protocols.http1 = {
      enable = true;
      closedLoopClients = [ 1 8 64 ];
    };
    runs = {
      # Repository calls block on JDBC, so the Pyronaut handler is synchronous and runs on IO threads.
      pyronaut-io = {
        imports = [ ../../sut/pyronaut ];
        pyronaut.threading = "io";
        benchmark.sut.environment = [ "MICRONAUT_ENVIRONMENTS=rows" ];
      };
      fastapi-granian = { imports = [ ../../sut/fastapi ]; benchmark.python.server = "granian"; };
    };
  };
}
