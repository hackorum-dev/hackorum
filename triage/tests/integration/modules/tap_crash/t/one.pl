use strict;
use warnings FATAL => "all";
use IPC::Run;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node = PostgreSQL::Test::Cluster->new("main");
$node->init;
$node->start;

plan tests => 1;
my $h = IPC::Run::start(
	[ 'psql', '-X', '-d', $node->connstr('postgres') . ' application_name=victim', '-c', 'SELECT pg_sleep(60)' ],
	'>', \my $out, '2>', \my $err);
$node->poll_query_until('postgres', "SELECT count(*) = 1 FROM pg_stat_activity WHERE application_name = 'victim'");
my $pid = $node->safe_psql('postgres', "SELECT pid FROM pg_stat_activity WHERE application_name = 'victim'");
kill 'ABRT', $pid;
$h->finish;
is($node->safe_psql('postgres', 'SELECT 1'), '1', 'after crash');
