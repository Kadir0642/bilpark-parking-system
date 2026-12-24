-- V12: indexes for the lists and money totals on parking_records (docs/yuk-testi.md 8.4, docs/olcekleme-plani.md).
-- Without them these queries read the whole table, so they slow down with every record (~260 thousand a year).
-- Only adds indexes: no row changes, an older app version works on this schema too.
--
-- Plain CREATE INDEX, not CONCURRENTLY: reads go on, writes to parking_records (check-out, runaway, cancellation) wait
-- until this file commits. Measured times: docs/olcekleme-plani.md. CONCURRENTLY cannot run in a transaction and
-- leaves an invalid index behind when it fails; this file either applies completely or not at all.

-- Last records of all streets, records of an entry date range
CREATE INDEX IF NOT EXISTS ix_parking_records_entry_time
    ON parking_records (entry_time DESC);

-- Last records of one street
CREATE INDEX IF NOT EXISTS ix_parking_records_street_entry
    ON parking_records (street, entry_time DESC);

-- Income by exit time (period totals, open shifts) and by vehicle type, answered from the index alone
CREATE INDEX IF NOT EXISTS ix_parking_records_status_exit
    ON parking_records (status, exit_time) INCLUDE (fee, vehicle_type);
