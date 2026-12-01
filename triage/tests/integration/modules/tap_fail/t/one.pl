use strict;
use warnings FATAL => "all";
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node = PostgreSQL::Test::Cluster->new("main");
$node->init;
$node->start;

is($node->safe_psql('postgres', 'SELECT 1'), '2', 'bug shows');
done_testing();
