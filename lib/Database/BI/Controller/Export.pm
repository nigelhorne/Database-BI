package Database::BI::Controller::Export;

use strict;
use warnings;

our $VERSION = '0.028.2';

use Mojo::Base 'Database::BI::Controller::Dashboard', -strict, -signatures;

use Carp		qw(croak carp);
use Cwd			qw(realpath);
use List::Util		qw(all min max sum);
use CGI::Info;
use CGI::Lingua;
use Database::BI::I18N ();
use Unicode::Normalize ();
use Database::BI::Tutorial;
use Database::BI::Util;
use Mojo::File;
use Mojo::JSON		qw(encode_json decode_json from_json to_json);
use Mojo::Parameters;
use Mojo::URL;
use Encode ();
use Mojo::Transaction::HTTP ();
use Database::BI::Alert ();
use Mojo::Util		qw(url_escape encode xml_escape secure_compare);
use Digest::SHA		qw(hmac_sha256_hex);
use Scalar::Util ();
use Database::BI::Password ();
use File::Path		qw(remove_tree);
use File::Spec;
use Fcntl		qw(:flock);
use File::Temp		qw(tempfile tempdir);
use Time::HiRes		();
use Readonly;
use Sub::Protected;

# A PDF of more rows than this is laid out in a process of its own (about 0.4 ms
# a row), so the worker goes on serving meanwhile; and how long that may take.
Readonly my $PDF_SUBPROCESS_ROWS => 2_000;
Readonly my $PDF_SUBPROCESS_SECONDS => 600;

# Most rows the server lays out in a PDF (config print_pdf_max_rows).
Readonly my $PDF_MAX_ROWS          => 50_000;

# _write_sqlite_db($self, $records, $columns, $table) -> $raw_bytes
#
# Purpose: $records as a SQLite database of one table, every column TEXT, as
#          the file's bytes.  Used by both _render_sqlite (HTTP download) and
#          export_write (filesystem write); Database::Join::Catalog writes it.
# Entry:   $records is an arrayref of hashrefs; $columns is an arrayref of names;
#          $table names the table, "data" unless given.  An extract passes
#          "extract", which Database::Abstraction before 0.54 needed (it could
#          not read a table called "data"); extracts already built use it.
# Exit:    Returns scalar binary string.  Croaks when it cannot be written.
# Side Effects: Catalog makes and removes one temporary file under tmpdir.
sub _write_sqlite_db ($self, $records, $columns, $table = 'data') {
	# D~ fix: an empty column list would be "CREATE TABLE data ()", which is
	# invalid SQLite syntax; this message is the one readers have seen.
	croak 'Cannot export SQLite: result set has no columns'
		unless @$columns;

	require Database::Join::Catalog;
	return Database::Join::Catalog->sqlite_bytes(table => $table, columns => $columns, rows => $records);
}

# _export_selection($self, $records, \@columns) -> ($records, \@columns)
#
# Purpose: Narrow an export to the columns the reader's table still shows, in
#          the table's order.  Deleting or dragging a column happens only in
#          the browser, so the Export panel sends what is left as repeated
#          xcol= and the server applies it here.
# Entry:   $self is the controller (called as a function: it only reads
#          params); $records are hashrefs, possibly locked (SQL backends), so
#          new hashes are built and the originals never written.
# Exit:    The same two refs when xcol is absent or names no column of the
#          view; otherwise new refs holding only the known, de-duplicated
#          names.  Unknown names are ignored, not an error.
sub _export_selection {
	my ($self, $records, $columns) = @_;
	my %known = map { $_ => 1 } @$columns;
	my %seen;
	my @keep = grep { $known{$_} && !$seen{$_}++ }
		grep { defined && length } @{ $self->every_param('xcol') };
	return ($records, $columns) unless @keep;
	return ([ map { _row_subset($_, \@keep) } @$records ], \@keep);
}

# _row_subset(\%row, \@columns) -> \%new_row
#
# Purpose: Copy the named columns of one row into a plain hash.  A column the
#          row lacks becomes undef: reading it directly would croak on a
#          locked (restricted) hash from a SQL backend.
sub _row_subset {
	my ($row, $columns) = @_;
	return +{ map { $_ => (exists $row->{$_} ? $row->{$_} : undef) } @$columns };
}

# _serialize_json($records, \@columns) -> $utf8_bytes
#
# Purpose: A JSON array of row objects whose keys follow @$columns.  A hash
#          has no order, so encode_json on the rows would list keys in any
#          order and a column the reader dragged would not stay put.
# Entry:   $records are hashrefs; $columns the names, in the order wanted.
# Exit:    UTF-8 bytes.  A column a row lacks is written as null.
sub _serialize_json {
	my ($records, $columns) = @_;
	my @names = map { encode_json($_) } @$columns;
	my @objects = map {
		my $row = _row_subset($_, $columns);
		'{' . join(',', map { $names[$_] . ':' . encode_json($row->{ $columns->[$_] }) } 0 .. $#names) . '}';
	} @$records;
	return '[' . join(',', @objects) . ']';
}

# _inert_cell($value) -> $value
#
# Purpose: A spreadsheet runs a cell that begins =, +, -, @, a tab or a return
#          as a formula, and the data may be a stranger's.  An apostrophe in
#          front makes it text.  A lone + or - is left alone, and so is
#          anything that reads as a number once a leading + is set aside (-5,
#          +1.5, -$1,000, +44 20 7946 0000): digits cannot run anything.
# Entry:   $value may be undef.
# Exit:    $value, with a leading apostrophe when it could be run.
sub _inert_cell {
	my ($value) = @_;
	return $value unless defined $value && $value =~ /\A(?:[=\@\t\r]|[+\-].)/s;
	(my $unsigned = $value) =~ s/\A\+(?![+\-])//;
	return defined Database::BI::Util::parse_number($unsigned) ? $value : "'$value";
}

# _serialize_csv($records, \@columns, $download) -> $utf8_string
#
#
# Purpose: Build a complete RFC 4180 CSV document (header + data rows) from
#          $records.  Shared by _render_csv (HTTP download) and the csv branch
#          of export_write (filesystem write) to eliminate duplicated logic.
# Entry:   $records is an arrayref of hashrefs; $columns is an arrayref of names.
#          $download is true for a file sent to a browser, which is opened in a
#          spreadsheet: its names and cells go through _inert_cell.  A file
#          saved on the server is read back (recipes, lookups), so it is exact.
# Exit:    Returns a UTF-8 Perl string ending with CRLF.
#
# Optimisation: rows are collected in @lines and joined in one operation.
# The previous pattern ($out .= _csv_row(...) per row) triggers O(N) string
# reallocations; joining a pre-built array is a single O(total_bytes) allocation.
# For exports of thousands of rows the difference is measurable.
#
# XS note: for very large exports, replacing _csv_row with Text::CSV_XS
# (available from CPAN) would further reduce serialisation time -- its C-level
# implementation is roughly 5-10x faster than the pure-Perl version here.
sub _serialize_csv {
	my ($records, $columns, $download) = @_;
	my $cell  = $download ? \&_inert_cell : sub { $_[0] };
	my @lines = Database::BI::Controller::Dashboard::_csv_row(map { $cell->($_) } @$columns);
	for my $row (@$records) {
		push @lines, Database::BI::Controller::Dashboard::_csv_row(map { $cell->($row->{$_}) } @$columns);
	}
	return encode('UTF-8', join('', @lines));
}

# _render_csv($self, $records, \@columns, $name) -> void (renders response)
#
# Purpose: Serialise $records to RFC 4180 CSV and emit as a UTF-8 download.
# Entry:   $name is a safe filename stem (alphanumeric/underscore).
# Exit:    Renders the Mojolicious response; does not return a meaningful value.
# Side Effects: Writes HTTP response headers and body.
sub _render_csv ($self, $records, $columns, $name) {
	$self->stash(buffer => 0);
	$self->res->headers->content_type('text/csv; charset=UTF-8');
	$self->res->headers->content_disposition(qq{attachment; filename="${name}.csv"});
	$self->render(data => _serialize_csv($records, $columns, 1));
}

# _render_pdf($self, $records, \@columns, $name, $label) -> void (renders response)
#
# Purpose: The view as a PDF made here, for views too many rows for the
#          browser to lay out.  A heading names the filters and time range;
#          sort=/dir= order the rows as the table showed them.
# Entry:   $name is a safe filename stem; $label the view's name.
# Exit:    Renders the PDF, or 413 past config print_pdf_max_rows (default
#          $PDF_MAX_ROWS).  Past $PDF_SUBPROCESS_ROWS rows it renders later,
#          from a subprocess (not on Windows, where Mojolicious has none).
sub _render_pdf ($self, $records, $columns, $name, $label) {
	my $max = $self->app->config('print_pdf_max_rows');
	$max = $PDF_MAX_ROWS unless defined $max && !ref $max && $max =~ /\A[0-9]+\z/ && $max > 0;
	if (@$records > $max) {
		return $self->render(status => 413,
			text => sprintf(Database::BI::Controller::Dashboard::_message_text('error_pdf_too_many'), scalar @$records, $max));
	}
	my $sort = $self->param('sort');
	if (defined $sort && length $sort && grep { $_ eq $sort } @$columns) {
		$records = Database::BI::Controller::Dashboard::_sort_records($records, $sort, ($self->param('dir') // '') eq 'desc' ? 'desc' : 'asc');
	}
	my $heading = Database::BI::Controller::Dashboard::view_heading($self, $label);
	require Database::BI::Pdf;
	my @cols = @$columns;
	my @lines = @{ $heading->{lines} };
	push @lines, scalar(@$records) . ' row' . (@$records == 1 ? '' : 's')
		. ', printed ' . Database::BI::Util::minute_stamp(localtime);
	my %page = (
		title   => $heading->{title},
		lines   => \@lines,
		columns => \@cols,
		rows    => [ map {
			my $r = $_;
			[ map { my $v = $r->{$_}; !defined $v ? '' : ref $v ? Mojo::JSON::encode_json($v) : $v } @cols ]
		} @$records ],
	);
	my $send = sub ($c, $pdf) {
		$c->stash(buffer => 0);
		$c->res->headers->content_type('application/pdf');
		$c->res->headers->content_disposition(qq{attachment; filename="${name}.pdf"});
		$c->render(data => $pdf);
	};
	return $self->$send(Database::BI::Pdf::table_pdf(%page))
		if @$records <= $PDF_SUBPROCESS_ROWS || $^O eq 'MSWin32';

	# Every message is worded above: the request's language does not last
	# past this action.
	$self->render_later;
	$self->inactivity_timeout($PDF_SUBPROCESS_SECONDS);
	require Mojo::IOLoop;
	Mojo::IOLoop->subprocess->run(
		sub { return Database::BI::Pdf::table_pdf(%page) },
		sub ($subprocess, $error, $pdf = undef) {
			return $self->reply->exception($error) if $error;
			$self->$send($pdf);
		},
	);
}

# _render_sqlite($self, $records, \@columns, $name) -> void (renders response)
#
# Purpose: Write $records to a SQLite database and emit it as a binary download.
# Entry:   $name is a safe filename stem.
# Exit:    Renders the Mojolicious response.
# Side Effects: Creates and unlinks a temporary file; writes HTTP response.
sub _render_sqlite ($self, $records, $columns, $name) {
	$self->stash(buffer => 0);
	my $data = eval { _write_sqlite_db($self, $records, $columns) };
	unless (defined $data) {
		$self->app->log->error('SQLite export failed: ' . Database::BI::Controller::Dashboard::_tidy_error($@));
		return $self->render(text => $self->_i18n('error_export_sqlite'), status => 500);
	}
	$self->res->headers->content_type('application/vnd.sqlite3');
	$self->res->headers->content_disposition(qq{attachment; filename="${name}.db"});
	$self->render(data => $data);
}

# _render_json($self, $records, \@columns, $name) -> void (renders response)
#
# Purpose: Emit $records as a JSON array download.
# Entry:   $records is an arrayref of hashrefs; $name is a safe filename stem.
# Exit:    Renders the Mojolicious response.
# Side Effects: Writes HTTP response headers and body.
sub _render_json ($self, $records, $columns, $name) {
	$self->stash(buffer => 0);
	$self->res->headers->content_disposition(qq{attachment; filename="${name}.json"});
	$self->res->headers->content_type('application/json;charset=UTF-8');
	$self->render(data => _serialize_json($records, $columns));
}

=head1 ACTIONS

=head2 export_data

C<GET /export> -- Stream the current logical view as a browser file download.

=head3 API SPECIFICATION

=head4 INPUT

  ?l=        string   (required) Left table spec.
  ?j=        string   (repeatable) Join steps.
  ?f=        string   (repeatable) Filter specs.
  ?format=   string   "csv" (default), "sqlite", "json" or "pdf".
  ?xcol=     string   (repeatable) Keep only these columns, in this order.

=head4 DOMAIN CONSTRAINTS: ?xcol=

Each C<xcol> is the exact name of one column of the view.  The file holds
those columns, in the order the C<xcol> values are given.

=over 4

=item Valid partitions

No C<xcol> at all: every column is exported, as before.  One or more names the
view has: only those columns.  The same name twice: the first one counts.

=item Ignored, not an error

A name the view does not have, or an empty value.  If no name is left after
this, every column is exported.  A column that a filter or a calculated field
uses can still be left out of the file: the rows are worked out first, and the
columns are chosen last.

=back

The Export panel sends one C<xcol> for each column its table still shows, in
the table's order.  Deleting a column, or dragging it to a new place, changes
only the page in the browser, so this is how the server learns about it.

=head4 DOMAIN CONSTRAINTS: ?format=

Exact lowercase string match.

=over 4

=item Valid partitions

C<csv> (explicit CSV), C<sqlite> (SQLite binary), C<json> (JSON array),
C<pdf> (a table under a heading naming the filters and time range; also
takes C<sort=> and C<dir=>; 413 past config C<print_pdf_max_rows>, default
200,000), absent/undef (defaults to CSV).

=item Invalid partitions (all fall back to CSV)

Any value not in the valid set (e.g. C<SQLITE>, C<Json>).

=back

=head4 OUTPUT

  200 text/csv                  Content-Disposition: attachment; filename=<name>.csv
  200 application/vnd.sqlite3   Content-Disposition: attachment; filename=<name>.db
  200 application/json          Content-Disposition: attachment; filename=<name>.json
  404 application/json          { "error": "Table not found" }
  500 text/plain                The SQLite file could not be built (no driver, no
                                temporary space); the reason goes to the log.

=head3 MESSAGES

  error_export_sqlite -- the SQLite file could not be built.

=head3 COMMON PITFALLS

=over 4

=item *

A link without C<xcol> exports every column, even if the page it came from had
columns deleted.  Only the Export panel adds C<xcol>.

=item *

C<xcol> names are matched exactly, including upper and lower case.  C<Name> and
C<name> are different columns.

=item *

If every C<xcol> is wrong (a typo, or a column that is not in this view), you
get all the columns, not an empty file.

=item *

In the JSON file each row is an object whose keys follow the column order.  A
row that has no value for a column gets C<null> for it, so every row has the
same keys.

=back

=head3 ENCODING

Column names and cell values may hold any UTF-8 text: accents, Chinese,
Arabic, emoji.  C<xcol> values must be sent as UTF-8 and percent-encoded in a
URL (C<caf%C3%A9> for a C<cafe> with an accent on the last letter).  CSV and JSON are written as UTF-8.

=head3 FORMAL SPECIFICATION

  export_data == lambda self .
    let (recs, cols, label) = _run_export_pipeline() in
    pre  recs /= undef
    let want = [c in params('xcol') | c /= '' /\ c in cols] in
    let keep = if want = [] then cols else dedupe(want) in
    post if format = 'sqlite' then render_sqlite(project(recs, keep), keep)
         else if format = 'json' then render_json(project(recs, keep), keep)
         else render_csv(project(recs, keep), keep)

=head3 EXAMPLE

  GET /export?l=table:sales&format=csv     -> downloads sales.csv
  GET /export?l=table:sales&format=sqlite  -> downloads sales.db
  GET /export?l=table:sales&format=json    -> downloads sales.json

  # Only two columns, name first:
  GET /export?l=table:sales&format=csv&xcol=name&xcol=id

=cut

sub export_data ($self) {
	my ($records, $columns, $left_label) = $self->_run_export_pipeline;
	return if $self->stash('_reduce_error');
	return $self->reply->not_found unless $records;

	# Surface schema-type-mismatch warnings in a response header so API
	# consumers (and the user via browser dev tools) can see them even
	# though exports render no HTML template.
	my $warnings = $self->stash('schema_warnings') // [];
	if (@$warnings) {
		my $hdr = join('; ', map { s/\s+/ /gr =~ s/^\s+|\s+$//gr } @$warnings);
		$self->res->headers->header('X-BI-Warnings' => $hdr);
	}

	($records, $columns) = _export_selection($self, $records, $columns);

	my $format = $self->param('format') // 'csv';
	(my $safe_name = lc $left_label) =~ s/[^a-z0-9_]+/_/g;

	return _render_pdf($self, $records, $columns, $safe_name, $left_label) if $format eq 'pdf';

	return $format eq 'sqlite' ? _render_sqlite($self, $records, $columns, $safe_name)
	     : $format eq 'json'   ? _render_json($self, $records, $columns, $safe_name)
	     :                       _render_csv($self, $records, $columns, $safe_name);
}

=head2 export_write

C<POST /export> -- Write the current logical view to a chosen filesystem path.

=head3 API SPECIFICATION

=head4 INPUT

  l=         string   (required) Left table spec.
  j=         string   (repeatable) Join steps.
  f=         string   (repeatable) Filter specs.
  xcol=      string   (repeatable) Keep only these columns, in this order (the
                      columns the table still shows).  Unknown names are ignored;
                      none left means every column.
  dir=       string   Target directory (must exist; resolved via realpath).  Inside
                      config file_roots and export_dirs when they are set.
  filename=  string   Output filename including extension.  Extension determines
                      format: C<.csv> -> RFC 4180 CSV; C<.sql> -> SQLite;
                      C<.json> -> JSON array of row objects.

=head4 DOMAIN CONSTRAINTS: xcol=

Same rule as for C<GET /export>.  Each C<xcol> names one column of the view.
The file holds those columns, in the order given.  Names the view lacks are
ignored, and if none are left every column is written.  The Export panel sends
the columns its table still shows, so a column you deleted in the page is not
saved, and a column you dragged to a new place is saved in the new place.  A
JSON file has its keys in that order too.

=head4 DOMAIN CONSTRAINTS: filename=

The extension check uses C</\.csv\z/i> (CSV), C</\.sql\z/i> (SQLite), or
C</\.json\z/i> (JSON): the C</i> flag makes matching case-insensitive, so
C<.CSV>, C<.SQL>, and C<.JSON> are accepted alongside lowercase forms.
Everything else returns 415.

Path separator characters (C</> and C<\>) in C<filename> are stripped
first via C<m{([^/\\]+)\z}> -- only the basename is kept, preventing
directory traversal.

=over 4

=item Valid partitions

C<report.csv>, C<report.sql>, C<report.json>, C<REPORT.CSV>, C<report.SQL>.
A single-character stem (C<a.csv>) is also valid.

=item Invalid partitions (415)

C<report.txt>, C<report> (no extension), empty string.

=back

=head4 OUTPUT

  200 application/json   { "saved": "/abs/path/to/file" }
  403 application/json   { "error": "..." }  -- a hidden target; dir outside
                                                  file_roots or export_dirs; a name
                                                  that is a link, folder or anything
                                                  but a plain file; or a request
                                                  another site's page made
  401 application/json   { "error": "..." }  -- password_hash set, not logged in
  404 application/json   { "error": "..." }  -- bad dir or table not found
  415 application/json   { "error": "..." }  -- unsupported extension
  500 application/json   { "error": "..." }  -- write failure

=head3 MESSAGES

  error_dir_not_found   -- realpath of dir failed or result is not a directory.
  error_ext_required    -- filename extension is not .csv, .sql or .json.
  error_hidden_target   -- the directory, after realpath, or the filename has a
                           part starting with a dot (~/.config, .vscode/,
                           .profile.json): those hold settings, and
                           GET /api/dirs never offers them.
  error_outside_roots   -- dir is outside config file_roots.
  error_outside_export_dirs
                        -- dir is outside config export_dirs.
  error_export_not_file -- the name is already a link, a folder or another
                           non-file: a link could lead the export anywhere.
  error_cross_site, error_host_refused
                        -- from request_refusal, before this action runs.
  error_write_failed    -- DBI or filesystem write threw.

A refusal names the folder as C<dir> spelled it, though the checks are made
on its realpath.  The C<saved> path of a success is the realpath: where the
file is.

The file is written to a temporary file (C<.bi-export-XXXXXXXX>) in C<dir> and
renamed over the name, so a reader never sees half a file and a link made
after the check is replaced, not followed.  It gets the replaced file's mode,
or C<0666 & ~umask> for a new one; on failure the temporary file is removed.

=head3 COMMON PITFALLS

=over 4

=item *

C<xcol> is a list, so send it once for each column (C<xcol=name&xcol=id>), not
as one comma-separated value.

=item *

A script that calls C<POST /export> without C<xcol> gets every column.

=item *

The file name decides the format.  C<report.json> is JSON even if you meant
CSV.

=item *

A column that is not in the view is skipped quietly.  Check the file if the
columns look wrong.

=back

=head3 ENCODING

C<filename> and the column names may hold any UTF-8 text.  The body must be
sent as UTF-8 (C<application/x-www-form-urlencoded>).  The file itself is
written as UTF-8, with no byte order mark.

=head3 FORMAL SPECIFICATION

  export_write == lambda self .
    let dir  = realpath(param('dir'))      in
    let file = dir / strip_path(param('filename')) in
    pre  is_dir(dir) /\ ext(file) in {csv, sql, json}
    let (recs, cols, _) = _run_export_pipeline() in
    pre  recs /= undef
    let want = [c in params('xcol') | c /= '' /\ c in cols] in
    let keep = if want = [] then cols else dedupe(want) in
    post spurt(file, serialise(project(recs, keep), keep))
         /\ render_json({ saved: file.to_string })

=head3 EXAMPLE

  POST /export  l=table:sales dir=/home/user/exports filename=report.csv
    -> { "saved": "/home/user/exports/report.csv" }

  # Only two columns, in this order:
  POST /export  l=table:sales dir=/home/user/exports filename=short.json
                xcol=name xcol=id
    -> { "saved": "/home/user/exports/short.json" }

=cut

sub export_write ($self) {
	my $dir      = $self->param('dir')      // '';
	my $filename = $self->param('filename') // '';

	if (my $refusal = Database::BI::Controller::Dashboard::_outside_roots($self, $dir) // Database::BI::Controller::Dashboard::_outside_export_dirs($self, $dir)) {
		return $self->render(json => { error => $refusal }, status => 403);
	}
	my $dest_dir = eval { Mojo::File->new($dir)->realpath };
	unless (defined $dest_dir && -d $dest_dir) {
		return $self->render(
			json   => { error => $self->_i18n('error_dir_not_found', $dir) },
			status => 404,
		);
	}

	# A NUL is not part of any file name, only a way of hiding the real extension.
	$filename = '' if $filename =~ /\0/;

	# Strip any path separators the browser might include.
	($filename) = $filename =~ m{([^/\\]+)\z};

	# A dot-folder or dot-file holds some program's settings (~/.config, a
	# .vscode/settings.json), which a .json export could replace.  The folder
	# list the panel offers (GET /api/dirs) leaves them out too.
	# The checks read the resolved folder; a refusal names the one the reader
	# asked for, as every other message does (macOS's tempdir is under /var,
	# a link to /private/var, so the two differ there).
	my $asked = Mojo::File->new($dir);
	my @names = (File::Spec->splitdir($dest_dir->to_string), $filename // '');
	if (grep { /\A\./ && $_ ne '.' && $_ ne '..' } @names) {
		return $self->render(
			json   => { error => $self->_i18n('error_hidden_target', $asked->child($filename // '')->to_string) },
			status => 403,
		);
	}
	my $format;
	if    ($filename && $filename =~ /\.csv\z/i)  { $format = 'csv';    }
	elsif ($filename && $filename =~ /\.sql\z/i)  { $format = 'sqlite'; }
	elsif ($filename && $filename =~ /\.json\z/i) { $format = 'json';   }
	else {
		return $self->render(
			json   => { error => $self->_i18n('error_ext_required') },
			status => 415,
		);
	}

	my ($records, $columns, $left_label) = $self->_run_export_pipeline;
	return if $self->stash('_reduce_error');
	return $self->render(json => { error => 'Table not found' }, status => 404)
		unless $records;

	($records, $columns) = _export_selection($self, $records, $columns);

	my $dest = $dest_dir->child($filename);
	# A link (or a folder, a pipe) already at the name is not replaced: written
	# through, a link inside the folders would put the export wherever it
	# points, outside file_roots or export_dirs, or into a dot-file.
	if (-l $dest || (-e $dest && !-f $dest)) {
		return $self->render(json => { error => sprintf(Database::BI::Controller::Dashboard::_message_text('error_export_not_file'), $asked->child($filename)->to_string) }, status => 403);
	}
	my $tmp;
	my $ok = eval {
		my $bytes = $format eq 'csv' ? _serialize_csv($records, $columns)
		          : $format eq 'json' ? _serialize_json($records, $columns)
		          : _write_sqlite_db($self, $records, $columns);
		# Written beside it and renamed over it: a rename replaces whatever
		# is at the name, a link made since the check included, and never
		# follows it, and a reader never sees half a file.
		(my $fh, $tmp) = tempfile('.bi-export-XXXXXXXX', DIR => $dest_dir->to_string, UNLINK => 0);
		binmode $fh;
		print {$fh} $bytes or croak "$tmp: $!";
		close $fh or croak "$tmp: $!";
		# tempfile makes it 0600: give it the mode of the file it replaces, as
		# writing over that one did, or the mode a new file gets.
		my @old = stat $dest->to_string;
		chmod(@old ? $old[2] & oct('7777') : 0666 & ~umask(), $tmp);
		rename $tmp, $dest->to_string or croak "$dest: $!";
		undef $tmp;
		1;
	};
	my $err = $@;
	unlink $tmp if defined $tmp;
	return $self->render(
		json   => { error => $self->_i18n('error_write_failed', Database::BI::Controller::Dashboard::_tidy_error($err)) },
		status => 500,
	) unless $ok;

	$self->render(json => { saved => $dest->to_string });
}

=head2 dirs_api

C<GET /api/dirs> -- Return a JSON directory listing for the export panel.

=head3 API SPECIFICATION

=head4 INPUT

  ?path=   string   Directory to list.  Default: the first config export_dirs
                    entry, else $HOME if it is inside file_roots, else the first
                    root.  Returns 404 when not a directory.  Hidden entries
                    (names starting with ".") are excluded.

=head4 OUTPUT

  200 application/json
    {
      "path":   "/abs/path",
      "parent": "/abs/parent" or null (at the filesystem root, or when the
                 parent is outside file_roots or export_dirs),
      "dirs":   [ { "name": "alpha", "path": "/abs/path/alpha" }, ... ]
    }

  403 application/json   { "error": "..." }  -- path outside file_roots or
                                                  export_dirs, whether or not it
                                                  exists
  404 application/json   { "error": "Not a directory" }

=head3 MESSAGES

  error_outside_roots, error_outside_export_dirs -- the 403 above.

=head3 FORMAL SPECIFICATION

  dirs_api == lambda self .
    let dir = realpath(param('path') // first(export_dirs) // first_root) in
    pre  inside(dir, file_roots) /\ inside(dir, export_dirs) /\ is_dir(dir)
    post render_json({ path: dir, parent: parent(dir), dirs: subdirs(dir) })

=head3 EXAMPLE

  GET /api/dirs?path=/home/user  -> {"path":"/home/user","parent":"/home","dirs":[...]}

=cut

sub dirs_api ($self) {
	my $raw = $self->param('path') // (Database::BI::Controller::Dashboard::_export_dirs($self))[0] // Database::BI::Controller::Dashboard::_first_root($self);
	if (my $refusal = Database::BI::Controller::Dashboard::_outside_roots($self, $raw) // Database::BI::Controller::Dashboard::_outside_export_dirs($self, $raw)) {
		return $self->render(json => { error => $refusal }, status => 403);
	}
	my $dir = eval { Mojo::File->new($raw)->realpath };
	return $self->render(json => { error => 'Not a directory' }, status => 404)
		unless defined $dir && -d $dir;

	my $listing = $self->_list_dir($dir, 0);
	my $parent  = $dir->dirname;
	my $up      = $parent->to_string ne $dir->to_string && !Database::BI::Controller::Dashboard::_outside_roots($self, $parent->to_string)
		&& !Database::BI::Controller::Dashboard::_outside_export_dirs($self, $parent->to_string);

	$self->render(json => {
		path   => $dir->to_string,
		parent => ($up ? $parent->to_string : undef),
		dirs   => $listing->{dirs},
	});
}

1;

__END__

=encoding utf8

=head1 NAME

Database::BI::Controller::Export - export, print and save on the server

=head1 VERSION

0.028.2

=head1 DESCRIPTION

Downloads in CSV, JSON, SQLite and PDF, saving on the server, and the folder chooser.

This class inherits L<Database::BI::Controller::Dashboard>, which holds the data pipeline and the
helpers every page shares.  The routes that reach its actions are in
L<Database::BI>.  What each action takes and returns is documented in
L<Database::BI::Controller::Dashboard>.

=head1 AUTHOR

Nigel Horne C<< <njh@nigelhorne.com> >>

=head1 LICENCE AND COPYRIGHT

Copyright 2026 Nigel Horne.

Usage is subject to the GPL2 licence terms.
If you use it,
please let me know.

=cut
