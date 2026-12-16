#!/usr/bin/env perl
# A heatmap's axes are in order, whatever order the rows name them in.

use strict;
use warnings;

use File::Temp qw(tempdir);
use Mojo::File qw(path);
use Test::Mojo;
use Test::Most;

my $dir = tempdir(CLEANUP => 1);
path($dir, 'mail.csv')->spurt(<<'CSV');
day,year,month,sent,owner
2026-12-13,2010,Jan,2/1/2026,b
2026-11-10,9,Feb,12/1/2025,a
2026-11-14,100,Mar,1/15/2026,b
CSV

my $t = Test::Mojo->new('Database::BI');
$t->app->config->{data_dir}  = $dir;
$t->app->config->{model_dir} = tempdir(CLEANUP => 1);

# The x labels of the heatmap on a page, in the order they are drawn
sub x_labels {
	my ($html) = @_;
	my ($json) = $html =~ /var data = (\[.*?\]);\s*\n/s;
	my %seen;
	return [ grep { !$seen{$_}++ } ($json // '') =~ /"x":"([^"]*)"/g ];
}

my %want = (
	day   => [ '2026-11-10', '2026-11-14', '2026-12-13' ],
	year  => [ '9', '100', '2010' ],
	sent  => [ '12\/1\/2025', '1\/15\/2026', '2\/1\/2026' ],
	month => [ 'Jan', 'Feb', 'Mar' ],
);

for my $col (sort keys %want) {
	$t->get_ok("/heatmap?l=table:mail&x=$col&y=owner")->status_is(200);
	my $got = x_labels($t->tx->res->text);
	s{\\?/}{\\/}g for @{$got};
	is_deeply($got, $want{$col}, "heatmap page: $col");
}

# A canvas card draws its own heatmap
$t->post_ok('/api/recipes/run' => json => { recipe => <<'RECIPE' })->status_is(200);
recipe "Order"
data table mail
canvas "Order"
    heatmap "Days"
        x day
        y owner
RECIPE
my ($id) = map { $_->{id} } @{ $t->get_ok('/api/analyses')->tx->res->json->{analyses} };
$t->get_ok("/a/$id")->status_is(200);
is_deeply(x_labels($t->tx->res->text), $want{day}, 'canvas card: day');

done_testing();
