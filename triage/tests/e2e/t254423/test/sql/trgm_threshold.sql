CREATE EXTENSION pg_trgm;
CREATE TABLE t (id int, s text);
INSERT INTO t SELECT g, string_agg(substr('bcdefghijklmnosuvwxyz', 1 + (abs(hashint4(g * 7 + i)) % 21), 1), '')
FROM generate_series(1, 20000) g, generate_series(1, 8) i GROUP BY g;
INSERT INTO t SELECT 100000 + g, 'pram' FROM generate_series(1, 50000) g;
CREATE INDEX t_trgm ON t USING gist (s gist_trgm_ops);
SET enable_indexscan = off;
SET enable_bitmapscan = off;
SELECT count(*) AS seq FROM t WHERE 'prat' <% s \gset
RESET enable_indexscan;
RESET enable_bitmapscan;
SET enable_seqscan = off;
SELECT count(*) AS gist FROM t WHERE 'prat' <% s \gset
SELECT :seq = :gist AS same;
