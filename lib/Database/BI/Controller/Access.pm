package Database::BI::Controller::Access;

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

# Shared with the base class by alias: one value, one definition.
our ($EXT_RE);
BEGIN {
	no warnings 'once';
	*EXT_RE = \$Database::BI::Controller::Dashboard::EXT_RE;
}

# Use \z (absolute end-of-string) not $ (which permits a trailing \n before \z).
# A query param decoded from "file.csv%0A" has basename "sales.csv\n"; without \z
# that passes the extension guard and reaches realpath with an embedded newline.
# Text formats an upload may be converted from another encoding (XML names its
# own; the rest are binary).
Readonly my $TEXT_EXT_RE   => qr/\.(?:csv|tsv|psv|json|jsonl|ndjson)\z/i;

# Maximum accepted upload body size.  Enforced both here (application layer)
# and via Mojolicious max_request_size (transport layer) set in startup().
# Must match $MAX_REQUEST_SIZE in BI.pm.
Readonly my $MAX_UPLOAD_MIB      => 50;

Readonly my $MAX_UPLOAD_BYTES    => $MAX_UPLOAD_MIB * 1_048_576;

# Wrong passwords per application (a test runs several) and remote address:
# epoch seconds of each, newest last.
my %LOGIN_FAILURES;

Readonly my $LOGIN_WINDOW   => 15 * 60;

Readonly my $LOGIN_ATTEMPTS => 10;

# request_refusal($c) -> $message | undef
#
# Purpose: Refuse a request that a hostile web page made through the reader's
#          browser.  The application has no login, so whatever can reach it
#          can write files (POST /export) and read any file (/open); listening
#          on 127.0.0.1 keeps other machines out but not other sites' pages.
# Entry:   A controller of the application, before dispatch.
# Exit:    The refusal message, or undef to let the request through.
#
# Three checks:
#   * No password, so only this machine: a request from an address that is
#     not loopback (as a trusted proxy reports it) is refused.
#   * DNS rebinding.  A page on evil.example whose name is made to resolve to
#     127.0.0.1 is the same origin as this server to the browser, so it can
#     read the replies too.  It still names its own host, so the Host must be
#     localhost, *.localhost, an IP address, or a name in config allowed_hosts
#     (['*'] lets every name in).  Behind a trusted reverse proxy, whose Host is
#     whatever the proxy sends, only allowed_hosts is checked, when it is set.
#   * Cross-site writes.  A form POST from another site needs no preflight.
#     For any method but GET, HEAD and OPTIONS, Sec-Fetch-Site (set by the
#     browser, not the page) must be same-origin or none; without it, an
#     Origin must name this host and port.  A request with neither is a
#     script or an old browser, and is let through: it is not a page of
#     another site acting with the reader's browser.
sub request_refusal {
	my ($c) = @_;
	my $req = $c->req;

	# With no password, only this machine.  Startup already refuses to listen
	# anywhere else, but a reverse proxy on this machine can still bring other
	# machines' requests in; trusted, it names them in X-Forwarded-For, which
	# is what remote_address then reads.  A Unix socket has no address, and is
	# this machine.
	my $hash = $c->app->config('password_hash');
	unless (defined $hash && length $hash) {
		my $from = $c->tx->remote_address // '';
		return Database::BI::Controller::Dashboard::_message_text('error_remote_needs_password')
			unless $from eq '' || $from =~ /\A(?:::ffff:)?127\./i || $from eq '::1';
	}

	my $host = lc($req->url->to_abs->host // '');
	if (length $host) {
		my $allowed = $c->app->config('allowed_hosts');
		my @allowed = ref($allowed) eq 'ARRAY' ? map { lc } grep { defined && !ref } @{$allowed} : ();
		my $listed  = grep { $_ eq '*' || $_ eq $host || (/\A\*(\..+)\z/ && substr($host, -length $1) eq $1) } @allowed;
		my $local   = $host eq 'localhost' || $host =~ /\.localhost\z/
			|| $host =~ /\A\d{1,3}(?:\.\d{1,3}){3}\z/ || $host =~ /[:\[]/;
		my $ok = $req->reverse_proxy ? (!@allowed || $listed) : ($local || $listed);
		return sprintf(Database::BI::Controller::Dashboard::_message_text('error_host_refused'), $host) unless $ok;
	}

	return if $req->method =~ /\A(?:GET|HEAD|OPTIONS)\z/;

	my $headers = $req->headers;
	my $site    = lc($headers->header('Sec-Fetch-Site') // '');
	if (length $site) {
		return if $site eq 'same-origin' || $site eq 'none';
		return sprintf(Database::BI::Controller::Dashboard::_message_text('error_cross_site'), $site);
	}
	my $origin = $headers->origin;
	return unless defined $origin;
	my $from = lc(Mojo::URL->new($origin)->host_port // '');
	my $to   = lc($req->url->to_abs->host_port // '');
	my $fwd  = $req->reverse_proxy ? lc($headers->header('X-Forwarded-Host') // '') : '';
	return if length($from) && ($from eq $to || (length($fwd) && $from eq $fwd));
	return sprintf(Database::BI::Controller::Dashboard::_message_text('error_cross_site'), $origin);
}

# _login_mark($self, $hash) -> $mark
#
# What a logged-in session holds: not the hash, which the readable cookie
# would hand to anyone who saw it, but an HMAC of it keyed by the secret.
sub _login_mark ($self, $hash) {
	return Digest::SHA::hmac_sha256_hex($hash, $self->app->secrets->[0]);
}

# _login_return($value) -> $path
#
# Where to go after logging in: a path on this site, never another site
# (//evil.example and /\evil.example are other sites to a browser).
sub _login_return {
	my ($value) = @_;
	return '/' unless defined $value && $value =~ m{\A/(?![/\\])} && $value !~ /[\x00-\x20\x7f\\]/;
	return '/' if $value =~ m{\A/log(?:in|out)\b};
	return $value;
}

# _login_hash($self) -> $hash | undef
sub _login_hash ($self) {
	my $hash = $self->app->config('password_hash');
	return (defined $hash && length $hash) ? $hash : undef;
}

sub _logged_in ($self) {
	my $hash = _login_hash($self) // return 1;
	return secure_compare($self->session('login') // '', _login_mark($self, $hash)) ? 1 : 0;
}

sub require_login ($self) {
	return 1 unless defined _login_hash($self);
	if (_logged_in($self)) {
		$self->stash(logged_in => 1);
		return 1;
	}

	my $req = $self->req;
	$self->stash(buffer => 0);
	if ($req->method =~ /\A(?:GET|HEAD)\z/ && ($req->headers->accept // '') =~ m{text/html}
			&& $req->url->path->to_string !~ m{\A/api/}) {
		my $url = Mojo::URL->new('/login')->query(return => $req->url->path_query);
		$self->redirect_to($url);
		return undef;
	}
	$self->render(json => { error => Database::BI::Controller::Dashboard::_message_text('error_login_required') }, status => 401);
	return undef;
}

sub _render_login ($self, %args) {
	my ($platform, $language) = $self->_resolve_template;
	$self->stash(buffer => 0);
	return $self->render(
		template    => "$platform/$language/login",
		handler     => 'tt',
		format      => 'html',
		title       => 'Log in',
		language    => $language,
		return_to   => _login_return(scalar $self->param('return')),
		login_error => $args{error} // '',
		login_off   => $args{login_off} ? 1 : 0,
		status      => $args{status} // 200,
	);
}

sub login_form ($self) {
	# With no password set the page says so, rather than offering a form that
	# could never succeed.
	return _render_login($self, login_off => 1) unless defined _login_hash($self);
	return $self->redirect_to(_login_return(scalar $self->param('return'))) if _logged_in($self);
	return _render_login($self);
}

sub login ($self) {
	my $hash = _login_hash($self);
	return $self->redirect_to('/') unless defined $hash;

	my $who      = $self->tx->remote_address // '';
	my $now      = time;
	my $failures = $LOGIN_FAILURES{ Scalar::Util::refaddr($self->app) } //= {};
	for my $addr (keys %{$failures}) {
		$failures->{$addr} = [ grep { $_ > $now - $LOGIN_WINDOW } @{ $failures->{$addr} } ];
		delete $failures->{$addr} unless @{ $failures->{$addr} };
	}
	my $seen = $failures->{$who} // [];
	if (@{$seen} >= $LOGIN_ATTEMPTS) {
		my $minutes = int(($seen->[0] + $LOGIN_WINDOW - $now + 59) / 60) || 1;
		return _render_login($self, error => sprintf(Database::BI::Controller::Dashboard::_message_text('error_login_locked'), $minutes), status => 429);
	}

	unless (Database::BI::Password::verify_password(scalar($self->param('password')) // '', $hash)) {
		push @{ $failures->{$who} //= [] }, $now;
		$self->app->log->warn("Wrong password from $who");
		return _render_login($self, error => Database::BI::Controller::Dashboard::_message_text('error_login_failed'), status => 401);
	}

	delete $failures->{$who};
	$self->session(login => _login_mark($self, $hash));
	return $self->redirect_to(_login_return(scalar $self->param('return')));
}

sub logout ($self) {
	$self->session(expires => 1);
	return $self->redirect_to(defined _login_hash($self) ? '/login' : '/');
}

=head1 ACTIONS

=head2 stat_api

C<GET /api/stat> -- Return filesystem metadata for a file path.

Used by the home page tooltip to show modification time and size for recently
opened files without a page reload.

=head3 API SPECIFICATION

=head4 INPUT

  ?path=   string   Absolute path to query.  Returns HTTP 400 when absent.

=head4 OUTPUT

  200 application/json   (file exists)
    { "exists": true, "path": "/resolved/path", "mtime": 1700000000, "size": 4096 }

  200 application/json   (file does not exist)
    { "exists": false, "path": "/original/path" }

  400 application/json   { "error": "\"path\" parameter is required" }

C<mtime> is Unix epoch seconds.  C<size> is bytes.  A missing/unresolvable
path returns HTTP 200 with C<exists: false> (not 404) so the UI can
distinguish "file was deleted" from a request error.

=head3 MESSAGES

  error_path_required   -- the "path" query parameter was not supplied.

=head3 FORMAL SPECIFICATION

  stat_api == lambda self .
    let path = param('path') in
    pre  path /= undef
    let file = realpath(path) in
    post if is_file(file) then
           render_json({ exists: true, mtime: mtime(file), size: size(file) })
         else render_json({ exists: false })

=head3 EXAMPLE

  GET /api/stat?path=/data/sales.csv
    -> { "exists": true, "path": "/data/sales.csv", "mtime": 1700000000, "size": 1234 }

  GET /api/stat?path=/deleted.csv
    -> { "exists": false, "path": "/deleted.csv" }

=cut

sub stat_api ($self) {
	my $path = $self->param('path');
	unless (defined $path && length $path) {
		return $self->render(
			json   => { error => $self->_i18n('error_path_required') },
			status => 400,
		);
	}

	my $file = eval { Mojo::File->new($path)->realpath };
	# Restrict to files with a supported data extension so stat_api cannot be
	# used as a filesystem oracle to probe /etc/shadow, /root/.ssh/, etc.; and,
	# with file_roots, to files inside them, said the same way.
	return $self->render(json => { exists => \0, path => $path })
		unless defined $file && -f $file && $file->basename =~ $EXT_RE && !Database::BI::Controller::Dashboard::_outside_roots($self, $path);

	my @s = stat $file->to_string;

	# For SQLite files, count user tables so the home-page tooltip can show
	# "SQLite database - N tables". Silently omit the count if the file is
	# not actually a SQLite file (e.g. a Berkeley DB .db file).
	my $table_count;
	if ($file->basename =~ /\.(?:sql|sqlite|sqlite3|db)\z/i) {
		eval {
			require Database::Join::Catalog;
			$table_count = scalar @{ Database::Join::Catalog->tables(file => $file->to_string) };
		};
	}

	$self->render(json => {
		exists => \1,
		path   => $file->to_string,
		mtime  => $s[9],
		size   => $s[7],
		(defined $table_count ? (table_count => $table_count) : ()),
	});
}

=head2 upload_file

C<POST /upload> -- Accept a drag-and-dropped data file and return a redirect URL.

The file is saved under its original filename in a managed subdirectory of
C<< <uploads_dir>/ >>.  The subdirectory name is randomised so that
concurrent uploads of files with the same name do not collide.

=head3 API SPECIFICATION

=head4 INPUT

Multipart form upload, field name: C<file>.

  file   upload   Supported extensions: csv, db, sql, xml, tsv, psv.

=head4 OUTPUT

  200 application/json   { "url": "/open?path=/abs/path/file.csv", "path": "/abs/path/file.csv",
                           "encoding": "UTF-8" }
  400 application/json   { "error": "No file received" }
  413 application/json   { "error": "File too large to upload (limit: 50 MB)" }
  415 application/json   { "error": "Unsupported file type. Accepted: ..." }
  500 application/json   { "error": "Could not save uploaded file" }

=head3 MESSAGES

  error_upload_none       -- no file was received in the multipart upload.
  error_upload_ext        -- the file's extension is not in the supported list.
  error_upload_too_large  -- the upload body exceeded MAX_UPLOAD_MIB (50 MiB).
  error_upload_save       -- move_to failed or the destination file was not
                             created (I/O error, full disk, permission error).
  upload_encoding_note    -- a CSV, TSV, PSV, JSON or JSON Lines upload was not
                             UTF-8; it was converted, and the reply's C<note>
                             and the table page say what it was read as.

=head3 IMPLEMENTATION NOTES

A text upload that is not valid UTF-8 is read as Windows-1252 and saved as
UTF-8; one with a UTF-16 byte-order mark is read as UTF-16 (C<_convert_upload>).
The reply then carries C<encoding> and C<note>, and C<url> ends C<&enc=NAME>,
which makes the table page show the note.  Other files are not touched.

The C<move_to> call is wrapped with the C<eval { ...; 1 }> idiom (not
C<eval {}> + C<if ($@)>).  Mojolicious dispatch and DESTROY-phase evals can
leave C<$@> set before the action runs; checking C<if ($@)> after a new eval
may fire falsely on that stale value.  C<eval { move_to(); 1 }> returns 1 on
success and C<undef> on exception, so the result is independent of any prior
C<$@> value.

=head3 FORMAL SPECIFICATION

  upload_file == lambda self .
    let upload = req.upload('file') in
    pre  upload /= undef /\ basename(upload.filename) =~ EXT_RE
         /\ NOT req->is_limit_exceeded
         /\ upload.size <= MAX_UPLOAD_BYTES
    let dest = uploads_dir/<random>/<filename> in
    let ok = eval { upload.move_to(dest); 1 } in
    pre  ok /\ -f dest
    post render_json({ url: '/open?path=' ++ url_escape(dest), path: dest })

=head3 EXAMPLE

  POST /upload  (multipart: file=@sales.csv)
    -> { "url": "/open?path=%2F...%2Fsales.csv", "path": "/.../.uploads/abc123/sales.csv" }

=cut

sub upload_file ($self) {
	my $upload = $self->req->upload('file');
	unless ($upload && $upload->filename) {
		return $self->render(
			json   => { error => $self->_i18n('error_upload_none') },
			status => 400,
		);
	}

	# Enforce upload size limit.  max_request_size in startup() sets the
	# transport-layer cap, but Mojolicious still calls the controller when the
	# limit fires (with req->is_limit_exceeded true and partial content in the
	# upload asset).  Check is_limit_exceeded first; fall through to an asset
	# size check as a belt-and-braces guard for any bytes that slipped through.
	if ($self->req->is_limit_exceeded || $upload->size > $MAX_UPLOAD_BYTES) {
		return $self->render(
			json   => { error => $self->_i18n('error_upload_too_large', $MAX_UPLOAD_MIB) },
			status => 413,
		);
	}

	# /s so .* matches \n; a percent-decoded newline inside a browser filename
	# must not silently truncate the directory-strip, leaving "dir\ncomponent" in.
	(my $filename = $upload->filename) =~ s{.*[/\\]}{}s;
	unless ($filename && $filename =~ $EXT_RE) {
		return $self->render(
			json   => { error => $self->_i18n('error_upload_ext') },
			status => 415,
		);
	}

	# Store uploads in <uploads_dir>/<random_subdir>/<original_filename>.  The
	# staging directory comes from the app (config uploads_dir, default
	# <app_home>/.uploads) so a deployment can point it at a writable disc and
	# a test can keep its uploads out of the directory another process clears.
	# Using the original filename is essential: Database::Abstraction derives
	# the table name from the file stem, so "sales.csv" must stay "sales.csv".
	# The random subdirectory prevents collisions from concurrent same-name uploads.
	my $uploads_base = $self->app->_uploads_dir;
	my $sub_dir = eval {
		$uploads_base->make_path unless -d $uploads_base;
		tempdir(DIR => $uploads_base->to_string, CLEANUP => 0);
	};
	unless (defined $sub_dir) {
		$self->app->log->error("Cannot stage an upload in $uploads_base: " . Database::BI::Controller::Dashboard::_tidy_error($@));
		return $self->render(
			json   => { error => $self->_i18n('error_upload_save') },
			status => 500,
		);
	}
	my $dest    = Mojo::File->new($sub_dir)->child($filename)->to_string;

	# move_to returns the destination Mojo::File on success; croaks on I/O
	# failure.  Wrap in eval so a disk error becomes a 500 JSON response
	# rather than a bare Mojolicious exception page.
	# Use the "eval { ...; 1 }" idiom: $ok is undef only when THIS eval
	# threw, avoiding false positives from a stale $@ left by Mojo's
	# internal dispatch code that runs before the controller action.
	my $ok = eval { $upload->move_to($dest); 1 };
	if (!$ok || !-f $dest) {
		remove_tree($sub_dir);
		return $self->render(
			json   => { error => $self->_i18n('error_upload_save') },
			status => 500,
		);
	}

	# A file that is not UTF-8 is converted, and the reply says what it was read as.
	my ($encoding, $converted) = $filename =~ $TEXT_EXT_RE ? _convert_upload($dest) : ('UTF-8', 0);
	$encoding //= 'UTF-8';

	$self->render(json => {
		url  => '/open?path=' . url_escape($dest) . ($converted ? '&enc=' . url_escape($encoding) : ''),
		path => $dest,
		encoding => $encoding,
		($converted ? (note => $self->_i18n('upload_encoding_note', $encoding)) : ()),
	});
}

# _convert_upload($path) -> ($encoding, $converted)
#
# Purpose: Names the encoding of an uploaded text file and, when it is not
#          UTF-8, rewrites it as UTF-8, which is what every reader here expects.
# Entry:   $path is the staged copy (nobody else reads it yet).
# Exit:    ('UTF-8', 0) for ASCII and UTF-8, with or without a BOM (a BOM is
#          read past elsewhere); ('UTF-16LE' | 'UTF-16BE', 1) for a file with
#          that BOM; ('Windows-1252', 1) for any other bytes, the encoding of
#          Excel's plain "CSV" on Windows (Latin-1 text reads the same except
#          for 0x80-0x9F).  An unreadable or unwritable file is left alone.
sub _convert_upload ($path) {
	local ($@, $!);
	my $bytes = eval { Mojo::File->new($path)->slurp };
	return ('UTF-8', 0) unless defined $bytes && length $bytes;
	my ($name, $text);
	if ($bytes =~ /\A\xFF\xFE(?!\x00\x00)/) {
		($name, $text) = ('UTF-16LE', Encode::decode('UTF-16LE', substr($bytes, 2)));
	} elsif ($bytes =~ /\A\xFE\xFF/) {
		($name, $text) = ('UTF-16BE', Encode::decode('UTF-16BE', substr($bytes, 2)));
	} elsif (eval { Encode::decode('UTF-8', $bytes, Encode::FB_CROAK() | Encode::LEAVE_SRC()); 1 }) {
		return ('UTF-8', 0);
	} else {
		($name, $text) = ('Windows-1252', Encode::decode('cp1252', $bytes));
	}
	my $ok = eval { Mojo::File->new($path)->spurt(Encode::encode('UTF-8', $text)); 1 };
	return $ok ? ($name, 1) : ('UTF-8', 0);
}

sub clear_uploads ($self) {
	my $uploads_dir = $self->app->_uploads_dir;

	return $self->render(json => { freed => 0, count => 0 })
		unless -d $uploads_dir;

	my ($freed, $count) = (0, 0);

	# Each upload lands in <uploads_dir>/<random_subdir>/<filename>.
	# Iterate the subdirs, tally file sizes, then remove each subdir tree.
	my $ok = eval {
		$uploads_dir->list({ dir => 1 })->each(sub {
			my ($entry) = @_;
			if (-d $entry) {
				$entry->list->each(sub {
					my ($file) = @_;
					return unless -f $file;
					$freed += (-s $file) // 0;
					$count++;
				});
				$entry->remove_tree;
			} elsif (-f $entry) {
				$freed += (-s $entry) // 0;
				$count++;
				unlink $entry->to_string;
			}
		});
		1;
	};
	unless ($ok) {
		$self->app->log->error("Cannot clear $uploads_dir: " . Database::BI::Controller::Dashboard::_tidy_error($@));
		return $self->render(json => { error => $self->_i18n('error_uploads_clear') }, status => 500);
	}

	$self->render(json => { freed => $freed, count => $count });
}


1;

__END__

=encoding utf8

=head1 NAME

Database::BI::Controller::Access - uploads, login and request checks

=head1 VERSION

0.028.2

=head1 DESCRIPTION

Uploads, the file information route, the login and the checks on who may make a request.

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
