use strict;
use warnings FATAL => "all";
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node = PostgreSQL::Test::Cluster->new("main");
$node->init;
$node->start;

use POSIX ();
plan tests => 1;
is($node->safe_psql('postgres', 'SELECT 1'), '1', 'one');
POSIX::_exit(0);
