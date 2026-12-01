setup
{
 CREATE TABLE t (id int);
 INSERT INTO t VALUES (1);
}

teardown
{
 DROP TABLE t;
}

session s1
step r1	{ SELECT id FROM t; }

session s2
step r2	{ SELECT id FROM t; }
