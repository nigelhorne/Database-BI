#!/usr/bin/env perl

# A zip archive is read as the first file in it that has a known extension:
# TikTok Studio's "download data" gives Overview_<date>_<id>_<name>.zip holding
# one Overview.xlsx, and that archive is opened as it comes, by DataSource, the
# pages and a recipe.  DataSource unpacks it into a folder of its own, so the
# columns keep the order the spreadsheet has.  t/gzip.t does the same for .gz.
#
#   prove -l t/zip.t

use strict;
use warnings;

use Test::Most;
use Test::Mojo;
use File::Spec;
use File::Temp qw(tempdir);
use IO::Compress::Zip qw(zip $ZipError);
use Mojo::Util qw(url_escape);

require Database::BI::Model::DataSource;
my $DS = 'Database::BI::Model::DataSource';

use Readonly;
Readonly my $ARCHIVE => 'Overview_2026-12-20_1798295556_someone';

sub zip_file {
	my ($dir, $name, %members) = @_;
	my $path = File::Spec->catfile($dir, $name);
	my $first = 1;
	for my $member (sort keys %members) {
		my $text = $members{$member};
		zip(\$text => $path, Name => $member, Append => !$first) or die "zip: $ZipError";
		$first = 0;
	}
	return $path;
}

my $csv = "Date,Video Views,Likes\nDecember 20,26,1\nDecember 21,43,0\n";

subtest 'the archive is the table, the member is the data' => sub {
	my $dir = tempdir(CLEANUP => 1);
	zip_file($dir, "$ARCHIVE.zip", 'Overview.csv' => $csv);
	my $src = $DS->new(directory => $dir, table => $ARCHIVE);
	is_deeply($src->columns, [ 'Date', 'Video Views', 'Likes' ], 'columns in the file\'s order');
	is(scalar @{ $src->fetch_all }, 2, 'both rows');
};

subtest 'the first member of a known kind is read' => sub {
	my $dir = tempdir(CLEANUP => 1);
	zip_file($dir, 'two.zip', 'a-readme.txt' => 'hello', 'b.csv' => $csv);
	my $src = $DS->new(directory => $dir, table => 'two');
	is(scalar @{ $src->fetch_all }, 2, 'the readme is passed over');
};

subtest 'name.csv.zip is the table name' => sub {
	my $dir = tempdir(CLEANUP => 1);
	zip_file($dir, 'shop.csv.zip', 'whatever.csv' => $csv);
	my $src = $DS->new(directory => $dir, table => 'shop');
	is(scalar @{ $src->fetch_all }, 2, 'read');
};

subtest 'bad archives say why' => sub {
	my $dir = tempdir(CLEANUP => 1);
	zip_file($dir, 'empty.zip', 'readme.txt' => 'nothing to read');
	throws_ok { $DS->new(directory => $dir, table => 'empty') } qr/holds no file this program can read/, 'no member of a known kind';

	open my $fh, '>', File::Spec->catfile($dir, 'fake.zip') or die $!;
	print {$fh} "this is not a zip file";
	close $fh;
	throws_ok { $DS->new(directory => $dir, table => 'fake') } qr/is not a readable zip file/, 'not a zip';

	no warnings 'once';
	local $Database::BI::Model::DataSource::GZ_MAX_MIB = 0;
	zip_file($dir, 'big.zip', 'big.csv' => $csv);
	throws_ok { $DS->new(directory => $dir, table => 'big') } qr/more than 0 MiB/, 'too big once unpacked';
};

subtest 'pages and a recipe open the archive as it is' => sub {
	my $dir = tempdir(CLEANUP => 1);
	my $zip = zip_file($dir, "$ARCHIVE.zip", 'Overview.csv' => $csv);
	my $t   = Test::Mojo->new('Database::BI');
	$t->app->config->{model_dir} = tempdir(CLEANUP => 1);
	$t->app->config->{data_dir}  = tempdir(CLEANUP => 1);

	my $page = $t->ua->get('/open?path=' . url_escape($zip))->result;
	is($page->code, 200, '/open');
	like($page->body, qr/<td[^>]*>43</, 'a value from the archive is on the page');

	my $json = $t->ua->get('/export?format=json&l=path:' . url_escape($zip))->result->json;
	is($json->[1]{'Video Views'}, 43, 'exported');

	my $run = $t->ua->post('/api/recipes/run' => json => {
		recipe => qq(recipe "Zipped"\ndata file "$zip"\nfield rate = Likes / Video_Views\n),
	})->result->json;
	ok($run->{ok}, "a recipe reads the archive") or diag explain $run;
};

subtest 'a zipped table merges with a plain one (Database::Join 0.012.1)' => sub {
	my $dir = tempdir(CLEANUP => 1);
	my $zip = zip_file($dir, "$ARCHIVE.zip", 'Overview.csv' => $csv);
	my $days = File::Spec->catfile($dir, 'days.csv');
	open my $fh, '>', $days or die $!;
	print {$fh} "Date,Weekend\nDecember 20,yes\nDecember 21,no\n";
	close $fh;
	my $t = Test::Mojo->new('Database::BI');
	$t->app->config->{model_dir} = tempdir(CLEANUP => 1);
	$t->app->config->{data_dir}  = tempdir(CLEANUP => 1);
	my $rows = $t->ua->get('/export?format=json&l=path:' . url_escape($zip)
		. '&j=' . url_escape("path:$days|Date|Date"))->result->json;
	is(scalar @{$rows}, 2, 'both days kept');
	is_deeply([ map { $_->{Weekend} } @{$rows} ], [ 'yes', 'no' ], 'the plain table\'s column joined on');
	is($rows->[1]{'Video Views'}, 43, 'the zipped table\'s values are there');
};

done_testing();
