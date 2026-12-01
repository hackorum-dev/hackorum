use strict;
use warnings FATAL => "all";
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node = PostgreSQL::Test::Cluster->new("main");
$node->init;
$node->start;

is($node->safe_psql('postgres', 'SELECT 1'), '1', 'one');

plan tests => 1;
sleep 600;
is(1, 1, "never");
