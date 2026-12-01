-- DuckDB plugin configuration
require("duckdb"):setup()

-- Add every directory visited in yazi to the zoxide database
require("zoxide"):setup({ update_db = true })
