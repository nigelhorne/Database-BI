package Database::BI::Controller::Charts;

use strict;
use warnings;

our $VERSION = '0.028.0';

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
our ($MAX_HISTOGRAM_BINS, @MEASURE_FNS, %SCATTER_SCHEMES);
BEGIN {
	no warnings 'once';
	*MAX_HISTOGRAM_BINS = \$Database::BI::Controller::Dashboard::MAX_HISTOGRAM_BINS;
	*MEASURE_FNS = \@Database::BI::Controller::Dashboard::MEASURE_FNS;
	*SCATTER_SCHEMES = \%Database::BI::Controller::Dashboard::SCATTER_SCHEMES;
}

# graph_view
#
# Purpose: Render a D3.js line chart from the current data pipeline.
# Entry:   Query params identical to /join (l=, j=, c=, f=, d=) plus:
#            x=<column>  -- X-axis column name
#            y=<column>  -- Y-axis column name (values must be numeric)
#            back=<url>  -- URL for the "Back to table" link (set by JS)
# Exit:    Emits a TT-rendered HTML page with a brush-to-zoom HTML::D3 snippet.
#          Each data point carries an "extra" hash of every column not used
#          as the X or Y axis; HTML::D3 displays these in the hover tooltip.
#          A "Reset zoom" button appears after the user brushes to zoom in.
#          Returns HTTP 400 for missing/invalid column names, 404 if the
#          data source cannot be opened, 200 with an error message when
#          no plottable rows exist.
sub graph_view ($self) {
	my $x_col      = $self->param('x')      // '';
	my $y_col      = $self->param('y')      // '';
	my $series_col = $self->param('series') // '';
	my $agg_fn     = lc($self->param('agg') // '');
	my $back       = Database::BI::Controller::Dashboard::_safe_back_url($self->param('back')) // '/';
	my $back2      = Database::BI::Controller::Dashboard::_safe_back_url($self->param('back2'));
	my $back2_lbl  = $self->param('back2_label') // '';

	return $self->render(text => 'Missing x or y column parameter', status => 400)
		unless length($x_col) && length($y_col);

	# ?agg= is the measure vocabulary the pivot and the stats page already use,
	# with no new names: a misspelt one is refused here rather than drawn as
	# nothing.  Absent, this route behaves exactly as it always has.
	if (length $agg_fn && !Database::BI::Controller::Dashboard::_measure_fn_ok($agg_fn)) {
		return $self->render(
			text   => $self->_i18n('error_agg_fn', $agg_fn, join(' ', @MEASURE_FNS)),
			status => 400,
		);
	}

	my ($src, $records, $columns) = $self->_run_pipeline_source;
	return $self->render(text => 'Could not open data source', status => 404)
		unless defined $records;

	my $span = $self->_span_calc_spec($columns, 'x');
	return $self->render(text => $span->{error}, status => 400) if $span && $span->{error};

	eval { ($records, $columns) = $self->_apply_calc_fields($records, $columns,
		($span ? { calc => $span->{calc} } : undef)) };
	if ($@) { (my $e = $@) =~ s/ at \S+ line \d+\.?\n?$//; return $self->render(text => $e, status => 400) }

	# Pre-filter before building pairs, same as _run_export_pipeline.
	return unless $self->_reduce_or_render(\$records, \$columns);

	my %col_set = map { $_ => 1 } @{$columns};
	return $self->render(text => "Column not found: $x_col", status => 400)
		unless $col_set{$x_col};
	return $self->render(text => "Column not found: $y_col", status => 400)
		unless $col_set{$y_col};
	if (length $series_col) {
		return $self->render(text => "Column not found: $series_col", status => 400)
			unless $col_set{$series_col};
	}

	# The x axis is the dimension span= buckets.
	$x_col = $span->{col} if $span;

	# --- Aggregated path: ?agg= plots one point per group of the x axis rather
	# than one per row, which is what turns a bucketed x into a timechart. ---
	if (length $agg_fn) {
		my $m = Database::BI::Controller::Dashboard::_visual_measure($agg_fn, $y_col);
		return $self->render(text => $m->{error}, status => 400) if $m->{error};

		my $agg_rows = $self->_grouped_totals(
			{ source => $src, records => $records },
			{
				by  => [ length($series_col) ? ($x_col, $series_col) : ($x_col) ],
				fn  => $m->{fn},
				val => $m->{val},
				as  => 'value',
			},
		);

		my (%value_of, %series_seen, @series_order, %bucket_seen, @bucket_order);
		for my $row (@$agg_rows) {
			my $bucket = Database::BI::Controller::Dashboard::_decode_cell($row->{$x_col} // '');
			next unless length $bucket;
			push @bucket_order, $bucket unless $bucket_seen{$bucket}++;
			my $name = length($series_col) ? Database::BI::Controller::Dashboard::_decode_cell($row->{$series_col} // '') : '';
			next if length($series_col) && !length $name;
			push @series_order, $name unless $series_seen{$name}++;
			$value_of{$bucket}{$name} = $row->{value};
		}

		# Buckets in label order: the ISO labels a time bucket produces sort
		# chronologically as strings, which is why they are ISO.
		my @buckets = sort @bucket_order;
		my @series  = sort @series_order;
		my $title   = "$m->{label} by $x_col" . (length($series_col) ? " and $series_col" : '');

		require HTML::D3;
		my ($chart_html, $point_count, @series_data);
		if (length $series_col) {
			@series_data = map {
				my $name = $_;
				my @points = map {
					defined $value_of{$_}{$name}
						? { label => $_, value => $value_of{$_}{$name} } : ()
				} @buckets;
				@points ? { name => $name, data => \@points } : ();
			} @series;
			return $self->render(
				text   => 'No plottable data: no rows have valid numeric values in the Y column.',
				status => 200,
			) unless @series_data;
			$point_count = scalar @series_data;
			$chart_html = HTML::D3->new(nonce => $self->csp_nonce, title => $title, width => 1100, height => 580)
				->render_multi_series_line_chart_snippet(\@series_data, { animated => 1 })->{html};
		} else {
			my @pairs = map {
				defined $value_of{$_}{''} ? [ $_, $value_of{$_}{''} ] : ()
			} @buckets;
			return $self->render(
				text   => 'No plottable data: no rows have valid numeric values in the Y column.',
				status => 200,
			) unless @pairs;
			$point_count = scalar @pairs;
			$chart_html = HTML::D3->new(nonce => $self->csp_nonce, title => $title, width => 1100, height => 580)
				->render_zoomable_line_chart_snippet(\@pairs, { animated => 1 })->{html};
		}
		utf8::decode($chart_html) unless utf8::is_utf8($chart_html);

		my %chart_spec = (
			kind   => 'graph',
			title  => $title,
			encode => {
				x => $x_col, y => $y_col,
				(length($series_col) ? (series => $series_col) : ()),
				agg => $m->{fn},
			},
		);
		my ($platform, $language) = $self->_resolve_template;
		my ($source_url, $source_accessed) = $self->_url_attribution;
		return $self->render(
			handler          => 'tt',
			template         => "$platform/$language/graph",
			format           => 'html',
			title            => $title,
			chart_html       => $chart_html,
			chart            => \%chart_spec,
			chart_json       => $self->_chart_json(\%chart_spec),
			back_url         => ($back2 // $back),
			back_label       => ($back2 ? ($back2_lbl || 'Back') : 'Back to table'),
			($back2 ? (back2_url => $back, back2_label => 'Back to table') : ()),
			point_count      => $point_count,
			source_url       => $source_url,
			source_accessed  => $source_accessed,
			language         => $language,
		);
	}

	# --- Multi-series path: ?series=<col> groups records into one line per value ---
	if (length $series_col) {
		my %by_series;
		my @series_order;
		for my $row (@{$records}) {
			my $x   = $row->{$x_col}      // '';
			my $y   = $row->{$y_col}      // '';
			my $grp = $row->{$series_col} // '';
			next unless length($x) && length($y) && length($grp);
			my $yn  = Database::BI::Controller::Dashboard::_numeric_cell($y);
			next unless defined $yn;
			unless (exists $by_series{$grp}) {
				push @series_order, $grp;
				$by_series{$grp} = [];
			}
			push @{$by_series{$grp}}, { label => Database::BI::Controller::Dashboard::_decode_cell($x), value => $yn };
		}

		return $self->render(
			text   => 'No plottable data: no rows have valid numeric values in the Y column.',
			status => 200,
		) unless @series_order;

		my @series_data = map { { name => $_, data => $by_series{$_} } } @series_order;

		my ($source_url, $source_accessed) = $self->_url_attribution;

		require HTML::D3;
		my $title   = "$y_col vs $x_col by $series_col";
		my $snippet = HTML::D3->new(nonce => $self->csp_nonce, title => $title, width => 1100, height => 580)
			->render_multi_series_line_chart_snippet(\@series_data, { animated => 1 });

		my $chart_html = $snippet->{html};
		utf8::decode($chart_html) unless utf8::is_utf8($chart_html);

		my %chart_spec = (
			kind   => 'graph',
			title  => $title,
			encode => { x => $x_col, y => $y_col, series => $series_col },
		);
		my ($platform, $language) = $self->_resolve_template;
		return $self->render(
			handler         => 'tt',
			template        => "$platform/$language/graph",
			format          => 'html',
			title           => $title,
			chart_html      => $chart_html,
			chart           => \%chart_spec,
			chart_json      => $self->_chart_json(\%chart_spec),
			back_url        => ($back2 // $back),
			back_label      => ($back2 ? ($back2_lbl || 'Back') : 'Back to table'),
			($back2 ? (back2_url => $back, back2_label => 'Back to table') : ()),
			point_count     => scalar @series_order,
			source_url      => $source_url,
			source_accessed => $source_accessed,
			language        => $language,
		);
	}

	# --- Single-series path (original behaviour when ?series= is absent) ---

	# Extract [label, value] pairs; skip rows where Y is missing or non-numeric.
	my @pairs;
	for my $row (@{$records}) {
		my $x  = $row->{$x_col} // '';
		my $y  = $row->{$y_col} // '';
		next unless length($x) && length($y);
		my $yn = Database::BI::Controller::Dashboard::_numeric_cell($y);
		next unless defined $yn;
		my %extra = map { $_ => Database::BI::Controller::Dashboard::_decode_cell($row->{$_}) } grep { $_ ne $x_col && $_ ne $y_col } @{$columns};
		push @pairs, [Database::BI::Controller::Dashboard::_decode_cell($x), $yn, \%extra];
	}

	return $self->render(
		text   => 'No plottable data: no rows have valid numeric values in the Y column.',
		status => 200,
	) unless @pairs;

	my @y_vals = map { $_->[1] } @pairs;
	my ($min_y, $max_y, $avg_y);

	# Try aggregate() push path for the global min/max/avg reference lines.
	# Falls back to List::Util on the already-extracted @y_vals when push is
	# not available (no source, filters active, or non-pushable column).
	my @f_specs    = grep { /\S/ } @{ Database::BI::Controller::Dashboard::_filter_specs($self) };
	my $has_filter = !!@f_specs;
	if (!$ENV{BI_FORCE_PERL_AGG} && $src && !$has_filter && !Database::BI::Controller::Dashboard::_dedup_requested($self)
		&& Database::BI::Controller::Dashboard::_measure_pushable($src, 'avg', $y_col, $records)) {
		my $ref = eval {
			$src->aggregate(
				by       => [],
				measures => [
					Database::BI::Controller::Dashboard::_measure('min', $y_col, 'lo'),
					Database::BI::Controller::Dashboard::_measure('max', $y_col, 'hi'),
					Database::BI::Controller::Dashboard::_measure('avg', $y_col, 'mean'),
				],
			)
		};
		if (!$@ && $ref && @$ref) {
			$min_y = $ref->[0]{lo};
			$max_y = $ref->[0]{hi};
			$avg_y = $ref->[0]{mean};
		}
	}
	# Perl fallback: compute from the already-stripped @y_vals.
	unless (defined $min_y) {
		require Statistics::Lite;
		$min_y = Statistics::Lite::min(@y_vals);
		$max_y = Statistics::Lite::max(@y_vals);
		$avg_y = Statistics::Lite::mean(@y_vals);
	}

	# The trend line: a least-squares fit of Y against the point's place on the
	# axis.  The axis is a d3.scalePoint, which spaces the points evenly whatever
	# their labels say, so the place (0, 1, 2, ...) is what makes the fit a
	# straight line on this chart.  The page refits the points in view after a
	# zoom, the same way; this is the whole chart's.
	my $trend = _trend_line(\@y_vals);

	my ($source_url, $source_accessed) = $self->_url_attribution;

	require HTML::D3;
	my $title   = "$y_col vs $x_col";
	my $snippet = HTML::D3->new(nonce => $self->csp_nonce, title => $title, width => 1100, height => 580)
		->render_zoomable_line_chart_snippet(\@pairs, { animated => 1 });

	my $chart_html = $snippet->{html};
	utf8::decode($chart_html) unless utf8::is_utf8($chart_html);

	my %chart_spec = (
		kind   => 'graph',
		title  => $title,
		encode => { x => $x_col, y => $y_col },
	);
	my ($platform, $language) = $self->_resolve_template;
	$self->render(
		handler          => 'tt',
		template         => "$platform/$language/graph",
		format           => 'html',
		title            => $title,
		chart_html       => $chart_html,
		chart            => \%chart_spec,
		chart_json       => $self->_chart_json(\%chart_spec),
		back_url         => ($back2 // $back),
		back_label       => ($back2 ? ($back2_lbl || 'Back') : 'Back to table'),
		($back2 ? (back2_url => $back, back2_label => 'Back to table') : ()),
		point_count      => scalar @pairs,
		ref_min_y        => $min_y,
		ref_max_y        => $max_y,
		ref_avg_y        => sprintf('%.4g', $avg_y),
		($trend ? (
			trend_slope     => sprintf('%.4g', $trend->{slope}),
			trend_intercept => sprintf('%.6g', $trend->{intercept}),
			trend_r2        => sprintf('%.2f', $trend->{r_squared}),
		) : ()),
		source_url       => $source_url,
		source_accessed  => $source_accessed,
		language         => $language,
	);
}

# _trend_line(\@y) -> { slope, intercept, r_squared } | undef
#
# The least-squares line through the values, each at its place 0, 1, 2, ...
# (Statistics::LineFit).  undef for fewer than two values, or when the fit
# fails.  A flat series has slope 0 and an R squared of 1 (LineFit's answer:
# the line passes through every point).
sub _trend_line {
	my ($ys) = @_;
	return undef unless ref $ys eq 'ARRAY' && @$ys >= 2;
	require Statistics::LineFit;
	my $fit = Statistics::LineFit->new;
	return undef unless $fit->setData([ 0 .. $#$ys ], $ys);
	my ($intercept, $slope) = $fit->coefficients;
	return undef unless defined $slope && defined $intercept;
	my $r2 = $fit->rSquared;
	return { slope => $slope, intercept => $intercept, r_squared => $r2 // 0 };
}

sub pie_view ($self) {
	my $cat_col      = $self->param('cat') // '';
	my $val_col      = $self->param('val') // '';
	my $donut        = $self->param('donut') ? 1 : 0;
	my $back         = Database::BI::Controller::Dashboard::_safe_back_url($self->param('back')) // '/';
	my $back2        = Database::BI::Controller::Dashboard::_safe_back_url($self->param('back2'));
	my $back2_lbl    = $self->param('back2_label') // '';

	return $self->render(text => 'Missing cat or val column parameter', status => 400)
		unless length($cat_col) && length($val_col);

	my ($src, $records, $columns) = $self->_run_pipeline_source;
	return $self->render(text => 'Could not open data source', status => 404)
		unless defined $records;

	my $span = $self->_span_calc_spec($columns, 'cat');
	return $self->render(text => $span->{error}, status => 400)
		if $span && $span->{error};

	eval { ($records, $columns) = $self->_apply_calc_fields($records, $columns,
		($span ? { calc => $span->{calc} } : undef)) };
	if ($@) { (my $e = $@) =~ s/ at \S+ line \d+\.?\n?$//; return $self->render(text => $e, status => 400) }

	return unless $self->_reduce_or_render(\$records, \$columns);

	my %col_set = map { $_ => 1 } @{$columns};
	return $self->render(text => "Column not found: $cat_col", status => 400)
		unless $col_set{$cat_col};

	# '__count__' is the sentinel value sent when the user picks "Count (rows)".
	my $count_mode = ($val_col eq '__count__');
	return $self->render(text => "Column not found: $val_col", status => 400)
		unless $count_mode || $col_set{$val_col};

	$cat_col = $span->{col} if $span;

	# Detect the currency symbol from the first non-empty source value.
	# This is a display concern; derive from the pre-filtered source rows so the
	# $/$GBP/EUR prefix on the legend is unchanged regardless of the push path.
	my $currency_symbol = '';
	if (!$count_mode) {
		for my $row (@$records) {
			my $v = $row->{$val_col} // '';
			next unless length($v);
			if ($v =~ /\A\s*\(?\s*([^\d\s.,\-\(])/) {
				$currency_symbol = $1;
				last;
			}
		}
	}

	# Aggregate via _grouped_totals (push path or Perl fold).
	my $agg_rows = $self->_grouped_totals(
		{ source => $src, records => $records },
		{
			by  => [$cat_col],
			fn  => $count_mode ? 'count' : 'sum',
			val => $count_mode ? undef   : $val_col,
			as  => 'value',
		},
	);

	# Top-N: keep the highest-N slices, aggregate the rest as "Other".
	my $topn_n = Database::BI::Controller::Dashboard::_whole_number($self->param('topn')) // 0;
	if ($topn_n > 0 && @$agg_rows > $topn_n) {
		my @sorted   = sort { ($b->{value} // 0) <=> ($a->{value} // 0) } @$agg_rows;
		my @top_agg  = @sorted[0 .. $topn_n - 1];
		my %top_cats = map { ($_->{$cat_col} // '') => 1 } @top_agg;
		my $other_rec = [
			grep { !$top_cats{$_->{$cat_col} // ''} } @$records
		];
		if (@$other_rec) {
			my $other = $self->_grouped_totals(
				{ source => undef, records => $other_rec },
				{ by  => [], fn  => ($count_mode ? 'count' : 'sum'),
				  val => ($count_mode ? undef : $val_col), as => 'value' },
			);
			push @top_agg, { $cat_col => 'Other', value => $other->[0]{value} }
				if @$other && defined $other->[0]{value};
		}
		$agg_rows = \@top_agg;
	}

	return $self->render(
		text   => 'No plottable data: no rows have valid data in the selected columns.',
		status => 200,
	) unless @$agg_rows;

	my @slices = map { [Database::BI::Controller::Dashboard::_decode_cell($_->{$cat_col}), $_->{value}] } @$agg_rows;

	my ($source_url, $source_accessed) = $self->_url_attribution;

	require HTML::D3;
	my $scheme  = Database::BI::Controller::Dashboard::_categorical_scheme($self->param('scheme'));
	my $title   = $count_mode ? "Count by $cat_col" : "$val_col by $cat_col";
	my $snippet = HTML::D3->new(nonce => $self->csp_nonce, title => $title, width => 600, height => 500)
		->render_pie_chart_snippet(\@slices, {
			animated     => 1,
			donut        => $donut,
			sort_slices  => 'value',
			max_slices   => 12,
			legend       => 1,
			color_scheme => $scheme,
		});

	my $chart_html = $snippet->{html};
	utf8::decode($chart_html) unless utf8::is_utf8($chart_html);

	my %chart_spec = (
		kind    => 'pie',
		title   => $title,
		encode  => { cat => $cat_col, value => $val_col },
		options => { scheme => $scheme, donut => $donut },
	);
	my ($platform, $language) = $self->_resolve_template;
	$self->render(
		handler          => 'tt',
		template         => "$platform/$language/pie",
		format           => 'html',
		title            => $title,
		chart_html       => $chart_html,
		chart            => \%chart_spec,
		chart_json       => $self->_chart_json(\%chart_spec),
		back_url         => ($back2 // $back),
		back_label       => ($back2 ? ($back2_lbl || 'Back') : 'Back to table'),
		($back2 ? (back2_url => $back, back2_label => 'Back to table') : ()),
		drill_back_url   => $back,
		slice_count      => scalar @slices,
		cat_col          => $cat_col,
		val_col          => $val_col,
		currency_symbol  => $currency_symbol,
		source_url       => $source_url,
		source_accessed  => $source_accessed,
		language         => $language,
	);
}

=head1 ACTIONS

=head2 heatmap_view

C<GET /heatmap> -- Render a D3.js grid heatmap for two categorical axes.

Accepts the same C<l=>, C<j=>, C<f=> pipeline params as C</join>, plus:

  x=<col>      X-axis (horizontal) categorical column (required)
  y=<col>      Y-axis (vertical) categorical column (required)
  val=<col>    Cell value column (optional; when absent, cells show row count)
  scheme=<name> D3 sequential colour scheme name (default: YlOrRd)
  show_val=1   Overlay the numeric value inside each cell
  back=<url>   URL for the "Back to table" breadcrumb link

An axis whose labels are all numbers, or all dates, is in order, with
C<(unparseable)> after them.  Any other axis (names, month names) is in the
order the rows first name its labels.  Canvas heatmap cards do the same.

=head3 API SPECIFICATION

=head4 INPUT

  l       spec     Required.  Left table spec (table:name or path:/abs/path).
  x       string   Required.  Name of the X-axis categorical column.
  y       string   Required.  Name of the Y-axis categorical column.
  val     string   Optional.  Name of the value column; omit for count mode.
  scheme  string   Optional.  D3 sequential colour scheme name.
  show_val flag    Optional.  Set to 1 to render values inside cells.
  back    url      Optional.  Safe back-link URL (sanitised by _safe_back_url).

=head4 OUTPUT

  200 text/html           Rendered heatmap page.
  200 text/plain          "No plottable data: ..." when grid is empty.
  400 text/plain          Missing x= or y= parameter.
  400 text/plain          Column not found: <col>.
  404 text/plain          "Could not open data source" when l= is absent/invalid.

=head3 MESSAGES

  error_heatmap_no_data -- no (x,y) pair has a non-empty value.

=head3 FORMAL SPECIFICATION

  heatmap_view == lambda self .
    pre length(x_col) > 0 /\ length(y_col) > 0
        /\ x_col in columns /\ y_col in columns
    let triples = { (row[x_col], row[y_col], row[val_col]) | row in records,
                    all three fields non-empty } in
    post render(heatmap, triples)

=head3 EXAMPLE

  GET /heatmap?l=table:sales&x=region&y=product&val=amount
    -> 200 HTML page containing D3 heatmap SVG

=cut

sub heatmap_view ($self) {
	my $x_col     = $self->param('x')        // '';
	my $y_col     = $self->param('y')        // '';
	my $val_col   = $self->param('val')      // '';
	my $scheme    = Database::BI::Controller::Dashboard::_sequential_scheme($self->param('scheme'));
	my $show_v    = $self->param('show_val') ? 1 : 0;
	my $back      = Database::BI::Controller::Dashboard::_safe_back_url($self->param('back')) // '/';
	my $back2     = Database::BI::Controller::Dashboard::_safe_back_url($self->param('back2'));
	my $back2_lbl = $self->param('back2_label') // '';

	return $self->render(text => 'Missing x or y column parameter', status => 400)
		unless length($x_col) && length($y_col);

	my ($src, $records, $columns) = $self->_run_pipeline_source;
	return $self->render(text => 'Could not open data source', status => 404)
		unless defined $records;

	my $span = $self->_span_calc_spec($columns, 'x');
	return $self->render(text => $span->{error}, status => 400)
		if $span && $span->{error};

	eval { ($records, $columns) = $self->_apply_calc_fields($records, $columns,
		($span ? { calc => $span->{calc} } : undef)) };
	if ($@) { (my $e = $@) =~ s/ at \S+ line \d+\.?\n?$//; return $self->render(text => $e, status => 400) }

	return unless $self->_reduce_or_render(\$records, \$columns);

	my %col_set = map { $_ => 1 } @{$columns};
	return $self->render(text => "Column not found: $x_col", status => 400)
		unless $col_set{$x_col};
	return $self->render(text => "Column not found: $y_col", status => 400)
		unless $col_set{$y_col};
	return $self->render(text => "Column not found: $val_col", status => 400)
		if length($val_col) && !$col_set{$val_col};

	# A heatmap's time dimension is its x axis, which is the one span= buckets.
	$x_col = $span->{col} if $span;

	# The aggregate returns groups ordered by (x,y) as text, so the axes come
	# from the filtered rows: the same order whatever the backend.
	my ($x_labels, $y_labels) = Database::BI::Controller::Dashboard::_heatmap_axes($records, $x_col, $y_col);

	# Aggregate with _grouped_totals (push or Perl fold).
	my $agg_rows = $self->_grouped_totals(
		{ source => $src, records => $records },
		{
			by  => [$x_col, $y_col],
			fn  => length($val_col) ? 'sum' : 'count',
			val => length($val_col) ? $val_col : undef,
			as  => 'value',
		},
	);

	my $triples = Database::BI::Controller::Dashboard::_heatmap_triples($agg_rows, $x_col, $y_col, $x_labels, $y_labels);

	return $self->render(
		text   => 'No plottable data: check that x and y columns contain values.',
		status => 200,
	) unless @{$triples};

	my ($source_url, $source_accessed) = $self->_url_attribution;

	require HTML::D3;
	my $title   = length($val_col) ? "$val_col by $x_col and $y_col"
	                                : "Count by $x_col and $y_col";
	my $snippet = HTML::D3->new(nonce => $self->csp_nonce, title => $title, width => 900, height => 500)
		->render_heatmap_snippet($triples, {
			x_label      => $x_col,
			y_label      => $y_col,
			val_label    => (length($val_col) ? $val_col : 'Count'),
			color_scheme => $scheme,
			show_values  => $show_v,
			animated     => 1,
		});

	my $chart_html = $snippet->{html};
	utf8::decode($chart_html) unless utf8::is_utf8($chart_html);

	my %chart_spec = (
		kind    => 'heatmap',
		title   => $title,
		encode  => { x => $x_col, y => $y_col, value => $val_col },
		options => { scheme => $scheme, show_values => $show_v },
	);
	my ($platform, $language) = $self->_resolve_template;
	$self->render(
		handler          => 'tt',
		template         => "$platform/$language/heatmap",
		format           => 'html',
		title            => $title,
		chart_html       => $chart_html,
		chart            => \%chart_spec,
		chart_json       => $self->_chart_json(\%chart_spec),
		cell_count       => scalar @{$triples},
		back_url         => ($back2 // $back),
		back_label       => ($back2 ? ($back2_lbl || 'Back') : 'Back to table'),
		($back2 ? (back2_url => $back, back2_label => 'Back to table') : ()),
		source_url       => $source_url,
		source_accessed  => $source_accessed,
		language         => $language,
	);
}

=head2 bar_view

C<GET /bar> -- Render a D3.js bar chart grouped by a categorical column.

Accepts the same C<l=>, C<j=>, C<f=> pipeline params as C</join>, plus:

  cat=<col>    Category (X-axis) column (required)
  val=<col>    Value column to sum per category; omit or use C<__count__>
               to count rows instead of summing (optional)
  orient=h     Horizontal bars (default: vertical)
  sort=value|label  Sort bars by descending value or ascending label
  max=N        Collapse bars beyond the top-N into an "Other" bar
  back=<url>   URL for the "Back to table" breadcrumb link

=head3 API SPECIFICATION

=head4 INPUT

  l       spec     Required.  Left table spec (table:name or path:/abs/path).
  cat     string   Required.  Name of the category column.
  val     string   Optional.  Name of the value column; use __count__ or
                   omit entirely to count rows per category.
  orient  string   Optional.  "h" for horizontal bars; default vertical.
  sort    string   Optional.  "value" or "label"; default file order.
  max     integer  Optional.  Collapse beyond top-N categories into "Other".
  back    url      Optional.  Safe back-link URL (sanitised by _safe_back_url).

=head4 OUTPUT

  200 text/html           Rendered bar chart page (SVG element id="bar_chart").
  200 text/plain          "No plottable data: ..." when no categories exist.
  400 text/plain          Missing cat= parameter.
  400 text/plain          Column not found: <col>.
  404 text/plain          "Could not open data source" when l= is absent/invalid.

=head3 MESSAGES

  error_bar_no_data -- no row has a non-empty category value.

=head3 FORMAL SPECIFICATION

  bar_view == lambda self .
    pre length(cat_col) > 0 /\ cat_col in columns
    let bars = { (cat, sum(val)) | row in records, row[cat_col] = cat,
                 val /= undef } in
    post render(bar, bars, orientation, sort, max_bars)

=head3 EXAMPLE

  GET /bar?l=table:sales&cat=region&val=amount&sort=value
    -> 200 HTML page with id="bar_chart" SVG element

=cut

sub bar_view ($self) {
	my $cat_col   = $self->param('cat')    // '';
	my $val_col   = $self->param('val')    // '';
	my $orient    = $self->param('orient') // 'vertical';
	my $sort      = $self->param('sort')   // 'none';
	my $max_bars  = int($self->param('max') || 0);
	my $back      = Database::BI::Controller::Dashboard::_safe_back_url($self->param('back')) // '/';
	my $back2     = Database::BI::Controller::Dashboard::_safe_back_url($self->param('back2'));
	my $back2_lbl = $self->param('back2_label') // '';

	return $self->render(text => 'Missing cat column parameter', status => 400)
		unless length($cat_col);

	my ($src, $records, $columns) = $self->_run_pipeline_source;
	return $self->render(text => 'Could not open data source', status => 404)
		unless defined $records;

	# span= buckets the category column by expanding into the calculated field a
	# reader could have typed, so the buckets come from the same arithmetic a
	# ?c= definition would use.  See _span_calc_spec.
	my $span = $self->_span_calc_spec($columns, 'cat');
	return $self->render(text => $span->{error}, status => 400)
		if $span && $span->{error};

	eval { ($records, $columns) = $self->_apply_calc_fields($records, $columns,
		($span ? { calc => $span->{calc} } : undef)) };
	if ($@) { (my $e = $@) =~ s/ at \S+ line \d+\.?\n?$//; return $self->render(text => $e, status => 400) }

	return unless $self->_reduce_or_render(\$records, \$columns);

	my %col_set = map { $_ => 1 } @{$columns};
	return $self->render(text => "Column not found: $cat_col", status => 400)
		unless $col_set{$cat_col};

	# '__count__' sentinel: count rows per category instead of summing a column.
	my $count_mode = ($val_col eq '__count__' || !length($val_col));
	return $self->render(text => "Column not found: $val_col", status => 400)
		unless $count_mode || $col_set{$val_col};

	# The chart groups by the bucket column the request asked for, if it did.
	$cat_col = $span->{col} if $span;

	# Aggregate via _grouped_totals (push path or Perl fold).
	my $agg_rows = $self->_grouped_totals(
		{ source => $src, records => $records },
		{
			by  => [$cat_col],
			fn  => $count_mode ? 'count' : 'sum',
			val => $count_mode ? undef   : $val_col,
			as  => 'value',
		},
	);

	# Top-N: keep the highest-N categories, aggregate the rest as "Other".
	my $topn_n = Database::BI::Controller::Dashboard::_whole_number($self->param('topn')) // 0;
	if ($topn_n > 0 && @$agg_rows > $topn_n) {
		my @sorted   = sort { ($b->{value} // 0) <=> ($a->{value} // 0) } @$agg_rows;
		my @top_agg  = @sorted[0 .. $topn_n - 1];
		my %top_cats = map { ($_->{$cat_col} // '') => 1 } @top_agg;
		my $other_rec = [
			grep { !$top_cats{$_->{$cat_col} // ''} } @$records
		];
		if (@$other_rec) {
			my $other = $self->_grouped_totals(
				{ source => undef, records => $other_rec },
				{ by  => [], fn  => ($count_mode ? 'count' : 'sum'),
				  val => ($count_mode ? undef : $val_col), as => 'value' },
			);
			push @top_agg, { $cat_col => 'Other', value => $other->[0]{value} }
				if @$other && defined $other->[0]{value};
		}
		$agg_rows = \@top_agg;
	}

	return $self->render(
		text   => 'No plottable data: no rows have valid data in the selected columns.',
		status => 200,
	) unless @$agg_rows;

	my @bars = map { [Database::BI::Controller::Dashboard::_decode_cell($_->{$cat_col}), $_->{value}] } @$agg_rows;

	my $orientation = ($orient eq 'h') ? 'horizontal' : 'vertical';
	my $sort_bars   = ($sort eq 'value' || $sort eq 'label') ? $sort : 'none';

	my ($source_url, $source_accessed) = $self->_url_attribution;

	require HTML::D3;
	my $title   = $count_mode ? "Count by $cat_col"
	                          : "$val_col by $cat_col";
	my $snippet = HTML::D3->new(nonce => $self->csp_nonce, title => $title, width => 800, height => 480)
		->render_bar_chart_snippet(\@bars, {
			animated     => 1,
			orientation  => $orientation,
			sort_bars    => $sort_bars,
			color        => 'categorical',
			show_values  => 0,
			value_label  => ($count_mode ? 'Count' : $val_col),
			x_label      => $cat_col,
			($max_bars > 0 ? (max_bars => $max_bars) : ()),
		});

	my $chart_html = $snippet->{html};
	utf8::decode($chart_html) unless utf8::is_utf8($chart_html);

	my %chart_spec = (
		kind    => 'bar',
		title   => $title,
		encode  => { cat => $cat_col, value => $val_col },
		options => { orientation => ($orient // 'v'), max_items => $max_bars },
	);
	my ($platform, $language) = $self->_resolve_template;
	$self->render(
		handler         => 'tt',
		template        => "$platform/$language/bar",
		format          => 'html',
		title           => $title,
		chart_html      => $chart_html,
		chart           => \%chart_spec,
		chart_json      => $self->_chart_json(\%chart_spec),
		bar_count       => scalar @bars,
		cat_col         => $cat_col,
		back_url        => ($back2 // $back),
		back_label      => ($back2 ? ($back2_lbl || 'Back') : 'Back to table'),
		($back2 ? (back2_url => $back, back2_label => 'Back to table') : ()),
		source_url      => $source_url,
		source_accessed => $source_accessed,
		language        => $language,
	);
}

sub scatter_view ($self) {
	my $x_col      = $self->param('x')      // '';
	my $y_col      = $self->param('y')      // '';
	my $series_col = $self->param('series') // '';
	my $size_col   = $self->param('size')   // '';
	my $scheme     = $self->param('scheme') // 'tableau10';
	my ($min_r, $max_r) = Database::BI::Controller::Dashboard::_scatter_radii($self->param('min_r'), $self->param('max_r'));
	my $back       = Database::BI::Controller::Dashboard::_safe_back_url($self->param('back')) // '/';
	my $back2      = Database::BI::Controller::Dashboard::_safe_back_url($self->param('back2'));
	my $back2_lbl  = $self->param('back2_label') // '';

	return $self->render(text => 'Missing x= parameter', status => 400) unless length $x_col;
	return $self->render(text => 'Missing y= parameter', status => 400) unless length $y_col;

	my ($src, $records, $columns) = $self->_run_pipeline_source;
	return $self->render(text => 'Could not open data source', status => 404) unless defined $records;

	eval { ($records, $columns) = $self->_apply_calc_fields($records, $columns) };
	if ($@) { (my $e = $@) =~ s/ at \S+ line \d+\.?\n?$//; return $self->render(text => $e, status => 400) }

	return unless $self->_reduce_or_render(\$records, \$columns);

	my %col_set = map { $_ => 1 } @{$columns};
	return $self->render(text => "Column not found: $x_col",      status => 400) unless $col_set{$x_col};
	return $self->render(text => "Column not found: $y_col",      status => 400) unless $col_set{$y_col};
	return $self->render(text => "Column not found: $series_col", status => 400)
		if length $series_col && !$col_set{$series_col};
	return $self->render(text => "Column not found: $size_col",   status => 400)
		if length $size_col && !$col_set{$size_col};

	if (length $series_col && !$SCATTER_SCHEMES{$scheme}) {
		return $self->render(text => "Unknown colour scheme: $scheme", status => 400);
	}

	my @points;
	for my $row (@$records) {
		my $xv = Database::BI::Controller::Dashboard::_numeric_cell($row->{$x_col} // '');
		my $yv = Database::BI::Controller::Dashboard::_numeric_cell($row->{$y_col} // '');
		next unless defined $xv && defined $yv;
		my %extra = map { $_ => Database::BI::Controller::Dashboard::_decode_cell($row->{$_} // '') }
		            grep { $_ ne $x_col && $_ ne $y_col } @$columns;
		my %pt_meta;
		$pt_meta{series} = Database::BI::Controller::Dashboard::_decode_cell($row->{$series_col}) if length $series_col;
		if (length $size_col) {
			my $sv = Database::BI::Controller::Dashboard::_numeric_cell($row->{$size_col} // '');
			$pt_meta{size} = $sv if defined $sv;
		}
		push @points, [$xv, $yv, \%extra, (%pt_meta ? \%pt_meta : ())];
	}

	return $self->render(
		text   => 'No plottable data: no rows have valid numeric values in both selected columns.',
		status => 200,
	) unless @points;

	my ($source_url, $source_accessed) = $self->_url_attribution;

	require HTML::D3;
	my $title   = "$y_col vs $x_col";
	my $snippet = HTML::D3->new(nonce => $self->csp_nonce, title => $title, width => 800, height => 480)
		->render_scatter_chart_snippet(\@points, {
			animated           => 1,
			x_label            => $x_col,
			y_label            => $y_col,
			(length $series_col ? (colour_by_series => 1, series_col => $series_col, scheme => $scheme) : ()),
			(length $size_col   ? (size_col => $size_col, radius_range => [$min_r, $max_r])            : ()),
		});

	my $chart_html = $snippet->{html};
	utf8::decode($chart_html) unless utf8::is_utf8($chart_html);

	my %chart_spec = (
		kind    => 'scatter',
		title   => $title,
		encode  => { x => $x_col, y => $y_col,
			(length $series_col ? (series => $series_col) : ()),
			(length $size_col   ? (size   => $size_col)   : ()),
		},
		# scheme= means nothing without series=, and is unchecked then, so it
		# is not saved: a canvas copy would otherwise carry ?scheme=Blues.  The
		# radii likewise only with size=.
		options => {
			(length $series_col ? (scheme => $scheme) : ()),
			(length $size_col   ? (min_r => $min_r, max_r => $max_r) : ()),
		},
	);
	my ($platform, $language) = $self->_resolve_template;
	$self->render(
		handler         => 'tt',
		template        => "$platform/$language/scatter",
		format          => 'html',
		title           => $title,
		chart_html      => $chart_html,
		chart           => \%chart_spec,
		chart_json      => $self->_chart_json(\%chart_spec),
		point_count     => scalar @points,
		x_col           => $x_col,
		y_col           => $y_col,
		back_url        => ($back2 // $back),
		back_label      => ($back2 ? ($back2_lbl || 'Back') : 'Back to table'),
		($back2 ? (back2_url => $back, back2_label => 'Back to table') : ()),
		source_url      => $source_url,
		source_accessed => $source_accessed,
		language        => $language,
	);
}

# ---------------------------------------------------------------------------
# Stacked bar chart  (GET /stacked)
# ---------------------------------------------------------------------------

sub stacked_view ($self) {
	my $cat_col   = $self->param('cat')    // '';
	# ?series= is the canonical spec name; ?seg= is the legacy alias (keep both).
	my $seg_col   = $self->param('series') // $self->param('seg') // '';
	my $val_col   = $self->param('val')    // '';
	my $orient    = $self->param('orient') // 'v';
	my $scheme    = Database::BI::Controller::Dashboard::_categorical_scheme($self->param('scheme'));
	my $back      = Database::BI::Controller::Dashboard::_safe_back_url($self->param('back')) // '/';
	my $back2     = Database::BI::Controller::Dashboard::_safe_back_url($self->param('back2'));
	my $back2_lbl = $self->param('back2_label') // '';

	return $self->render(text => 'Missing cat= parameter',    status => 400) unless length $cat_col;
	return $self->render(text => 'Missing series= parameter', status => 400) unless length $seg_col;

	my ($src, $records, $columns) = $self->_run_pipeline_source;
	return $self->render(text => 'Could not open data source', status => 404) unless defined $records;

	my $span = $self->_span_calc_spec($columns, 'cat');
	return $self->render(text => $span->{error}, status => 400) if $span && $span->{error};

	eval { ($records, $columns) = $self->_apply_calc_fields($records, $columns,
		($span ? { calc => $span->{calc} } : undef)) };
	if ($@) { (my $e = $@) =~ s/ at \S+ line \d+\.?\n?$//; return $self->render(text => $e, status => 400) }

	return unless $self->_reduce_or_render(\$records, \$columns);

	my %col_set = map { $_ => 1 } @{$columns};
	return $self->render(text => "Column not found: $cat_col", status => 400) unless $col_set{$cat_col};
	return $self->render(text => "Column not found: $seg_col", status => 400) unless $col_set{$seg_col};

	my $count_mode = (!length $val_col || $val_col eq '__count__');
	return $self->render(text => "Column not found: $val_col", status => 400)
		unless $count_mode || $col_set{$val_col};

	$cat_col = $span->{col} if $span;

	# Aggregate by [cat, seg] via _grouped_totals to respect the governing
	# invariant (all numbers from a single path) and to get ascending key order.
	my $agg_rows = $self->_grouped_totals(
		{ source => $src, records => $records },
		{
			by  => [$cat_col, $seg_col],
			fn  => $count_mode ? 'count' : 'sum',
			val => $count_mode ? undef   : $val_col,
			as  => 'value',
		},
	);

	# render_stacked_bar_snippet accepts flat [{cat_col=>,seg_col=>,val_col=>}] rows
	# and handles the stacking itself; only include pairs actually returned (no phantom
	# zero cells for missing intersections).
	my @data = map {
		my $cat = Database::BI::Controller::Dashboard::_decode_cell($_->{$cat_col} // '');
		my $seg = Database::BI::Controller::Dashboard::_decode_cell($_->{$seg_col} // '');
		(length $cat && length $seg)
			? { cat => $cat, seg => $seg, val => $_->{value} }
			: ()
	} @$agg_rows;

	return $self->render(
		text   => 'No plottable data: no rows have valid data in the selected columns.',
		status => 200,
	) unless @data;

	my ($source_url, $source_accessed) = $self->_url_attribution;

	require HTML::D3;
	my $title   = $count_mode ? "Count by $cat_col and $seg_col"
	                          : "$val_col by $cat_col and $seg_col";
	my $snippet = HTML::D3->new(nonce => $self->csp_nonce, title => $title, width => 900, height => 500)
		->render_stacked_bar_snippet(\@data, {
			orient  => ($orient eq 'h') ? 'h' : 'v',
			x_label => $cat_col,
			scheme  => $scheme,
		});

	my $chart_html = $snippet->{html};
	utf8::decode($chart_html) unless utf8::is_utf8($chart_html);

	my %chart_spec = (
		kind    => 'stacked',
		title   => $title,
		encode  => { cat => $cat_col, series => $seg_col, value => $val_col },
		options => { orientation => $orient, scheme => $scheme },
	);
	my ($platform, $language) = $self->_resolve_template;
	$self->render(
		handler         => 'tt',
		template        => "$platform/$language/stacked",
		format          => 'html',
		title           => $title,
		chart_html      => $chart_html,
		chart           => \%chart_spec,
		chart_json      => $self->_chart_json(\%chart_spec),
		bar_count       => scalar(grep { defined $_->{cat} } @data),
		back_url        => ($back2 // $back),
		back_label      => ($back2 ? ($back2_lbl || 'Back') : 'Back to table'),
		($back2 ? (back2_url => $back, back2_label => 'Back to table') : ()),
		source_url      => $source_url,
		source_accessed => $source_accessed,
		language        => $language,
	);
}

# ---------------------------------------------------------------------------
# Combo bar+line chart  (GET /combo)
# ---------------------------------------------------------------------------

sub combo_view ($self) {
	# ?cat= is the canonical spec name; ?x= is the legacy alias (keep both).
	my $x_col      = $self->param('cat') // $self->param('x') // '';
	# ?bar_val= is the canonical spec name; ?bar= is the legacy alias (keep both).
	my $bar_col    = $self->param('bar_val')  // $self->param('bar')  // '';
	# ?line_val= is the canonical spec name; ?line= is the legacy alias (keep both).
	my $line_col   = $self->param('line_val') // $self->param('line') // '';
	my $bar_label  = $self->param('bar_label')   // '';
	my $line_label = $self->param('line_label')  // '';
	my $scheme     = Database::BI::Controller::Dashboard::_optional_scheme($self->param('scheme'));
	my $back       = Database::BI::Controller::Dashboard::_safe_back_url($self->param('back')) // '/';
	my $back2      = Database::BI::Controller::Dashboard::_safe_back_url($self->param('back2'));
	my $back2_lbl  = $self->param('back2_label') // '';

	return $self->render(text => 'Missing cat= parameter',      status => 400) unless length $x_col;
	return $self->render(text => 'Missing bar_val= parameter',  status => 400) unless length $bar_col;
	return $self->render(text => 'Missing line_val= parameter', status => 400) unless length $line_col;

	my ($src, $records, $columns) = $self->_run_pipeline_source;
	return $self->render(text => 'Could not open data source', status => 404) unless defined $records;

	my $span = $self->_span_calc_spec($columns, 'cat', 'x');
	return $self->render(text => $span->{error}, status => 400) if $span && $span->{error};

	eval { ($records, $columns) = $self->_apply_calc_fields($records, $columns,
		($span ? { calc => $span->{calc} } : undef)) };
	if ($@) { (my $e = $@) =~ s/ at \S+ line \d+\.?\n?$//; return $self->render(text => $e, status => 400) }

	return unless $self->_reduce_or_render(\$records, \$columns);

	my %col_set = map { $_ => 1 } @{$columns};
	return $self->render(text => "Column not found: $x_col",    status => 400) unless $col_set{$x_col};
	return $self->render(text => "Column not found: $bar_col",  status => 400) unless $col_set{$bar_col};
	return $self->render(text => "Column not found: $line_col", status => 400) unless $col_set{$line_col};

	$x_col = $span->{col} if $span;

	# Aggregate bar and line measures separately via _grouped_totals so both
	# use the same path (push or fold) and produce ascending x-axis order.
	# A category missing from one result set renders as a gap (undef), not zero.
	my $bar_rows = $self->_grouped_totals(
		{ source => $src, records => $records },
		{ by => [$x_col], fn => 'sum', val => $bar_col,  as => 'bar_val' },
	);
	my $line_rows = $self->_grouped_totals(
		{ source => $src, records => $records },
		{ by => [$x_col], fn => 'sum', val => $line_col, as => 'line_val' },
	);

	# Merge: build a lookup from both result sets and walk the union of categories.
	my (%bar_map, %line_map, @x_order, %x_seen);
	for my $r (@$bar_rows) {
		my $xv = Database::BI::Controller::Dashboard::_decode_cell($r->{$x_col} // '');
		next unless length $xv;
		push @x_order, $xv unless $x_seen{$xv}++;
		$bar_map{$xv} = $r->{bar_val};
	}
	for my $r (@$line_rows) {
		my $xv = Database::BI::Controller::Dashboard::_decode_cell($r->{$x_col} // '');
		next unless length $xv;
		push @x_order, $xv unless $x_seen{$xv}++;
		$line_map{$xv} = $r->{line_val};
	}

	my @data = map { {
		x        => $_,
		bar_val  => $bar_map{$_},   # undef = gap in bar series
		line_val => $line_map{$_},  # undef = gap in line series
	} } @x_order;

	return $self->render(
		text   => 'No plottable data: no rows have valid data in the selected columns.',
		status => 200,
	) unless @data;

	my ($source_url, $source_accessed) = $self->_url_attribution;

	require HTML::D3;
	my $eff_bar_lbl  = $bar_label  || $bar_col;
	my $eff_line_lbl = $line_label || $line_col;
	my $title        = "$eff_bar_lbl and $eff_line_lbl by $x_col";
	my $snippet = HTML::D3->new(nonce => $self->csp_nonce, title => $title, width => 900, height => 500)
		->render_combo_snippet(\@data, {
			bar_label  => $eff_bar_lbl,
			line_label => $eff_line_lbl,
			($scheme ? (scheme => $scheme) : ()),
		});

	my $chart_html = $snippet->{html};
	utf8::decode($chart_html) unless utf8::is_utf8($chart_html);

	my %chart_spec = (
		kind   => 'combo',
		title  => $title,
		encode => { x => $x_col, bar => $bar_col, line => $line_col },
		($scheme ? (options => { scheme => $scheme }) : ()),
	);
	my ($platform, $language) = $self->_resolve_template;
	$self->render(
		handler         => 'tt',
		template        => "$platform/$language/combo",
		format          => 'html',
		title           => $title,
		chart_html      => $chart_html,
		chart           => \%chart_spec,
		chart_json      => $self->_chart_json(\%chart_spec),
		point_count     => scalar @data,
		back_url        => ($back2 // $back),
		back_label      => ($back2 ? ($back2_lbl || 'Back') : 'Back to table'),
		($back2 ? (back2_url => $back, back2_label => 'Back to table') : ()),
		source_url      => $source_url,
		source_accessed => $source_accessed,
		language        => $language,
	);
}

# ---------------------------------------------------------------------------
# Treemap  (GET /treemap)
# ---------------------------------------------------------------------------

# _tile_colour_measure($self, $fn, $col) -> \%measure | { error => $text }
#
# The measure a treemap's tiles are coloured by: $fn (color_agg=, or a card's
# options.color_agg) of $col, average when $fn is absent or empty, since a
# margin or a rating is read as an average rather than a total.  A name that
# is not an aggregate function comes back as { error }, worded as the
# function check elsewhere words it.  /treemap and a canvas treemap card both
# ask here, so they accept and refuse the same names.
sub _tile_colour_measure ($self, $fn, $col) {
	$fn = (defined $fn && !ref $fn) ? lc $fn : '';
	$fn = 'avg' unless length $fn;
	return { error => $self->_i18n('error_agg_fn', $fn, join(' ', @MEASURE_FNS)) }
		unless Database::BI::Controller::Dashboard::_measure_fn_ok($fn);
	return Database::BI::Controller::Dashboard::_visual_measure($fn, $col);
}

# _tile_colours($self, $source, \@records, $cat_col, \%measure) -> \%colour_of
#
# The number each treemap tile is coloured by: the measure (from
# _visual_measure) folded per value of $cat_col, keyed by the raw value.  With
# $cat_col undef it is one total over every row, under the key ''.  A group
# whose result is not a finite number has no entry, and its tile is drawn
# grey.  /treemap and a canvas treemap card both fold here, so a card saved
# from the page is coloured by the same numbers.
sub _tile_colours ($self, $source, $records, $cat_col, $m) {
	my $rows = $self->_grouped_totals(
		{ source => $source, records => $records },
		{ by  => [ defined $cat_col ? ($cat_col) : () ],
		  fn  => $m->{fn}, val => $m->{val}, as => 'colour' },
	);
	my %colour_of;
	for my $r (@$rows) {
		my $v = $r->{colour};
		next unless defined $v && Scalar::Util::looks_like_number($v) && $v !~ /\A\s*[-+]?(?:nan|inf)/i;
		$colour_of{ defined $cat_col ? ($r->{$cat_col} // '') : '' } = $v + 0;
	}
	return \%colour_of;
}

sub treemap_view ($self) {
	# ?group= is the canonical spec name; ?cat= is the legacy alias (keep both).
	my $cat_col   = $self->param('group') // $self->param('cat') // '';
	# ?size= is the canonical spec name; ?val= is the legacy alias (keep both).
	my $val_col   = $self->param('size')  // $self->param('val') // '';
	my $scheme    = Database::BI::Controller::Dashboard::_categorical_scheme($self->param('scheme'));
	my $back      = Database::BI::Controller::Dashboard::_safe_back_url($self->param('back')) // '/';
	my $back2     = Database::BI::Controller::Dashboard::_safe_back_url($self->param('back2'));
	my $back2_lbl = $self->param('back2_label') // '';

	# ?color= shades each tile by a second column, folded per tile with
	# ?color_agg= (default avg: a margin or a rating is read as an average, not
	# a total) on the sequential ?color_scheme=, as the heatmap's cells are.
	my $color_col    = $self->param('color') // '';
	my $color_m      = length $color_col
		? _tile_colour_measure($self, $self->param('color_agg'), $color_col)
		: undef;
	my $color_scheme = Database::BI::Controller::Dashboard::_sequential_scheme($self->param('color_scheme'));

	return $self->render(text => 'Missing group= parameter', status => 400) unless length $cat_col;
	return $self->render(text => $color_m->{error}, status => 400) if $color_m && $color_m->{error};

	my ($src, $records, $columns) = $self->_run_pipeline_source;
	return $self->render(text => 'Could not open data source', status => 404) unless defined $records;

	my $span = $self->_span_calc_spec($columns, 'group', 'cat');
	return $self->render(text => $span->{error}, status => 400) if $span && $span->{error};

	eval { ($records, $columns) = $self->_apply_calc_fields($records, $columns,
		($span ? { calc => $span->{calc} } : undef)) };
	if ($@) { (my $e = $@) =~ s/ at \S+ line \d+\.?\n?$//; return $self->render(text => $e, status => 400) }

	return unless $self->_reduce_or_render(\$records, \$columns);

	my %col_set = map { $_ => 1 } @{$columns};
	return $self->render(text => "Column not found: $cat_col", status => 400) unless $col_set{$cat_col};

	my $count_mode = (!length $val_col || $val_col eq '__count__');
	return $self->render(text => "Column not found: $val_col", status => 400)
		unless $count_mode || $col_set{$val_col};
	return $self->render(text => "Column not found: $color_col", status => 400)
		if length $color_col && !$col_set{$color_col};

	$cat_col = $span->{col} if $span;

	my $agg_rows = $self->_grouped_totals(
		{ source => $src, records => $records },
		{
			by  => [$cat_col],
			fn  => $count_mode ? 'count' : 'sum',
			val => $count_mode ? undef   : $val_col,
			as  => 'value',
		},
	);

	my $colour_of = $color_m
		? _tile_colours($self, $src, $records, $cat_col, $color_m)
		: {};

	# Top-N: keep the highest-N tiles, aggregate the rest as "Other".
	my $topn_n = Database::BI::Controller::Dashboard::_whole_number($self->param('topn')) // 0;
	if ($topn_n > 0 && @$agg_rows > $topn_n) {
		my @sorted   = sort { ($b->{value} // 0) <=> ($a->{value} // 0) } @$agg_rows;
		my @top_agg  = @sorted[0 .. $topn_n - 1];
		my %top_cats = map { ($_->{$cat_col} // '') => 1 } @top_agg;
		my $other_rec = [
			grep { !$top_cats{$_->{$cat_col} // ''} } @$records
		];
		if (@$other_rec) {
			my $other = $self->_grouped_totals(
				{ source => undef, records => $other_rec },
				{ by  => [], fn  => ($count_mode ? 'count' : 'sum'),
				  val => ($count_mode ? undef : $val_col), as => 'value' },
			);
			if (@$other && defined $other->[0]{value}) {
				push @top_agg, { $cat_col => 'Other', value => $other->[0]{value} };
				# Other's colour is its own rows', not an average of averages.
				# The key is the tile, so a category itself named Other is
				# drawn with this one, as its area already is.
				$colour_of->{Other} = _tile_colours($self, undef, $other_rec, undef, $color_m)->{''}
					if $color_m;
			}
		}
		$agg_rows = \@top_agg;
	}

	return $self->render(
		text   => 'No plottable data: no rows have valid data in the selected column.',
		status => 200,
	) unless @$agg_rows;

	my @data = map {
		my $cv = $colour_of->{ $_->{$cat_col} // '' };
		+{ path => 'Root/' . Database::BI::Controller::Dashboard::_decode_cell($_->{$cat_col}), value => $_->{value},
		   (defined $cv ? (color_value => $cv) : ()) }
	} @$agg_rows;

	my ($source_url, $source_accessed) = $self->_url_attribution;

	require HTML::D3;
	my $title   = $count_mode ? "Treemap of $cat_col by count" : "Treemap of $cat_col by $val_col";
	$title     .= " coloured by $color_m->{label}" if $color_m;
	my $snippet = HTML::D3->new(nonce => $self->csp_nonce, title => $title, width => 800, height => 500)
		->render_treemap_snippet(\@data, {
			scheme => $scheme,
			($color_m ? (color_scheme => $color_scheme, color_label => $color_m->{label}) : ()),
		});

	my $chart_html = $snippet->{html};
	utf8::decode($chart_html) unless utf8::is_utf8($chart_html);

	my %chart_spec = (
		kind    => 'treemap',
		title   => $title,
		encode  => { cat => $cat_col, value => $val_col,
			($color_m ? (color => $color_col) : ()) },
		options => { scheme => $scheme,
			($color_m ? (color_agg => $color_m->{fn}, color_scheme => $color_scheme) : ()) },
	);
	my ($platform, $language) = $self->_resolve_template;
	$self->render(
		handler         => 'tt',
		template        => "$platform/$language/treemap",
		format          => 'html',
		title           => $title,
		chart_html      => $chart_html,
		chart           => \%chart_spec,
		chart_json      => $self->_chart_json(\%chart_spec),
		tile_count      => scalar @data,
		cat_col         => $cat_col,
		drill_back_url  => $back,
		back_url        => ($back2 // $back),
		back_label      => ($back2 ? ($back2_lbl || 'Back') : 'Back to table'),
		($back2 ? (back2_url => $back, back2_label => 'Back to table') : ()),
		source_url      => $source_url,
		source_accessed => $source_accessed,
		language        => $language,
	);
}

# ---------------------------------------------------------------------------
# Histogram  (GET /histogram)
# ---------------------------------------------------------------------------

sub histogram_view ($self) {
	my $col       = $self->param('col')   // '';
	my $_bins_raw = $self->param('bins');
	my $bins      = (defined $_bins_raw && length $_bins_raw) ? $_bins_raw : 10;
	my $scheme    = Database::BI::Controller::Dashboard::_optional_scheme($self->param('scheme'));
	my $back      = Database::BI::Controller::Dashboard::_safe_back_url($self->param('back')) // '/';
	my $back2     = Database::BI::Controller::Dashboard::_safe_back_url($self->param('back2'));
	my $back2_lbl = $self->param('back2_label') // '';

	return $self->render(text => 'Missing col= parameter', status => 400) unless length $col;

	my ($src, $records, $columns) = $self->_run_pipeline_source;
	return $self->render(text => 'Could not open data source', status => 404) unless defined $records;

	eval { ($records, $columns) = $self->_apply_calc_fields($records, $columns) };
	if ($@) { (my $e = $@) =~ s/ at \S+ line \d+\.?\n?$//; return $self->render(text => $e, status => 400) }

	return unless $self->_reduce_or_render(\$records, \$columns);

	my %col_set = map { $_ => 1 } @{$columns};
	return $self->render(text => "Column not found: $col", status => 400) unless $col_set{$col};

	my @values;
	for my $row (@$records) {
		my $v = Database::BI::Controller::Dashboard::_numeric_cell($row->{$col} // '');
		push @values, $v if defined $v;
	}

	return $self->render(
		text   => 'No plottable data: no rows have valid numeric values in the selected column.',
		status => 200,
	) unless @values;

	$bins = Database::BI::Controller::Dashboard::_whole_number($bins) // ($bins =~ /\A\d+\z/ ? $MAX_HISTOGRAM_BINS : 1);	# more digits than a number holds is a lot of bins
	$bins = 1   if $bins < 1;
	$bins = $MAX_HISTOGRAM_BINS if $bins > $MAX_HISTOGRAM_BINS;

	# Server-side binning: compute equal-width bins over the data range.
	# Values equal to $max land in the highest bin (no overflow bar).
	# Uses the same bin-boundary logic as Calc.pm bin() to stay consistent with
	# ?c=band:bin(col,width) computed columns on the same data.
	use POSIX qw(floor);
	my $min_v = min(@values);
	my $max_v = max(@values);
	my @bin_data;
	if ($min_v == $max_v) {
		# All values identical: one bin.
		push @bin_data, { label => "$min_v", count => scalar @values, lo => $min_v, hi => $min_v };
	} else {
		my $raw_w = ($max_v - $min_v) / $bins;
		# Round up to a "nice" width using 10 significant digits (same guard as Calc bin()).
		my $width = sprintf('%.10g', $raw_w) + 0;
		$width = $raw_w if $width <= 0;  # safety: never produce zero width
		my $fmt = ($width == int($width)) ? '%d' : '%g';

		# Build bin boundaries.
		my @bin_counts;
		my @bin_los;
		for my $i (0 .. $bins - 1) {
			push @bin_los, $min_v + $i * $width;
			push @bin_counts, 0;
		}

		# Assign each value to a bin.
		for my $v (@values) {
			my $idx = floor(sprintf('%.10g', ($v - $min_v) / $width) + 0);
			$idx = $bins - 1 if $idx >= $bins;  # max value -> last bin
			$idx = 0         if $idx < 0;
			$bin_counts[$idx]++;
		}

		for my $i (0 .. $bins - 1) {
			next unless $bin_counts[$i];
			my $lo  = $bin_los[$i];
			my $hi  = $lo + $width;
			my $lbl = sprintf("[${fmt},${fmt})", $lo, $hi);
			push @bin_data, { label => $lbl, count => $bin_counts[$i], lo => $lo, hi => $hi };
		}
	}

	my ($source_url, $source_accessed) = $self->_url_attribution;

	require HTML::D3;
	my $title   = "Distribution of $col";
	my $snippet = HTML::D3->new(nonce => $self->csp_nonce, title => $title, width => 800, height => 480)
		->render_histogram_snippet(\@bin_data, {
			binned  => 1,
			x_label => $col,
			($scheme ? (scheme => $scheme) : ()),
		});

	my $chart_html = $snippet->{html};
	utf8::decode($chart_html) unless utf8::is_utf8($chart_html);

	my %chart_spec = (
		kind    => 'histogram',
		title   => $title,
		encode  => { value => $col },
		options => { bins => $bins, ($scheme ? (scheme => $scheme) : ()) },
	);
	my ($platform, $language) = $self->_resolve_template;
	$self->render(
		handler          => 'tt',
		template         => "$platform/$language/histogram",
		format           => 'html',
		title            => $title,
		chart_html       => $chart_html,
		chart            => \%chart_spec,
		chart_json       => $self->_chart_json(\%chart_spec),
		value_count      => scalar @values,
		bins             => $bins,
		back_url         => ($back2 // $back),
		back_label       => ($back2 ? ($back2_lbl || 'Back') : 'Back to table'),
		($back2 ? (back2_url => $back, back2_label => 'Back to table') : ()),
		source_url       => $source_url,
		source_accessed  => $source_accessed,
		language         => $language,
	);
}

# ---------------------------------------------------------------------------
# Word cloud  (GET /wordcloud)
# ---------------------------------------------------------------------------

# The words that say nothing about the data: without them a cloud of a notes
# column is all "the" and "and".  English, like the only page language the
# templates have.  ?stop= adds to this list for one request rather than
# replacing it, so adding a word never silently brings back the ones this list
# already removes.
my %STOP_WORD = map { $_ => 1 } qw(
	a about above after again against all also am an and any are as at be
	because been before being below between both but by can could did do does
	doing down during each few for from further had has have having he her here
	hers herself him himself his how i if in into is it its itself just me more
	most my myself no nor not now of off on once only or other our ours ourselves
	out over own same she should so some such than that the their theirs them
	themselves then there these they this those through to too under until up
	very was we were what when where which while who whom why will with would
	you your yours yourself yourselves
);

# _percent_encode($text) -> $url_component
#
# Purpose: Percent-encode one value for a query string.
# Notes:   url_escape() works on bytes, so a decoded (character) string is
#          encoded to UTF-8 first; otherwise "caf\x{e9}" would become "caf%E9" and a
#          browser would read that back as Latin-1.
sub _percent_encode {
	my ($text) = @_;
	my $bytes = defined $text ? "$text" : '';
	utf8::encode($bytes) if utf8::is_utf8($bytes);
	return url_escape($bytes);
}

# _word_tokens($text, $minlen) -> @words
#
# Purpose: The words in one cell, lower-cased and split on everything that is
#          neither a letter, a digit nor an apostrophe.
# Entry:   $text is a cell (may be undef); $minlen is the shortest word kept.
# Exit:    The words at least $minlen characters long that contain a letter.
#          A run of digits alone is kept -- a year or a model number can be the
#          point of a column -- while a run of punctuation is not a word at all.
# Notes:   A CSV cell arrives as bytes, so it is decoded first (the same
#          _decode_cell() every page uses): without that, \p{L} would see the
#          bytes of "caf\x{e9}" and split the word in two.  The apostrophe stays
#          inside a word, so O'Brien is one word rather than "o" and "brien".
sub _word_tokens {
	my ($text, $minlen) = @_;
	return () unless defined $text && length $text;

	my @words = split /[^\p{L}\p{N}']+/, lc Database::BI::Controller::Dashboard::_decode_cell($text);
	for my $word (@words) {
		$word =~ s/\A'+//;
		$word =~ s/'+\z//;
	}

	return grep { length($_) >= $minlen && /\p{L}/ } @words;
}

# _wordcloud_option($raw, $default, $min, $max) -> $n
#
# Purpose: One of the two counts a cloud takes -- how many words to show, how
#          short a word may be.
# Notes:   A value that is absent or unreadable is the default, not the minimum:
#          ?topn= with nothing after it must not silently show a single word.
sub _wordcloud_option {
	my ($raw, $default, $min, $max) = @_;

	my $n = (defined $raw && !ref $raw && $raw =~ /\A\d+\z/) ? int $raw : $default;
	$n = $min if $n < $min;
	$n = $max if $n > $max;
	return $n;
}

# _wordcloud_counts($records, $col, $topn, $minlen, $extra_stop) -> \%cloud
#
# Purpose: The words a text column repeats and how often each appears, ranked,
#          which is what both the /wordcloud page and a canvas's word-cloud card
#          draw.  One function, so the page and the card cannot count differently.
# Entry:   $records is a list of rows; $col names the text column; $topn is how
#          many words to return; $minlen is the shortest word kept; $extra_stop
#          is the reader's own stoplist ("apple,pear"), added to the built-in
#          one rather than replacing it.
# Exit:    { words => [ { word, count }, ... ] } in cloud order -- count
#          descending, then alphabetically -- with distinct (every different word
#          seen, before truncation), total (words counted) and rows (rows read).
# Notes:   A word counts once per row that contains it, so a long note does not
#          outweigh ten short rows that say the same thing.
sub _wordcloud_counts {
	my ($records, $col, $topn, $minlen, $extra_stop) = @_;

	my %stop = %STOP_WORD;
	for my $extra (split /[\s,]+/, $extra_stop // '') {
		$stop{ lc $extra } = 1 if length $extra;
	}

	my (%count, $row_count);
	for my $row (@$records) {
		$row_count++;
		my %seen;
		$count{$_}++ for grep { !$seen{$_}++ && !$stop{$_} }
			_word_tokens($row->{$col}, $minlen);
	}

	my $total = sum(values %count) // 0;
	my @words = sort { $count{$b} <=> $count{$a} || $a cmp $b } keys %count;
	my $distinct = scalar @words;
	@words = @words[0 .. $topn - 1] if @words > $topn;

	return {
		words    => [ map { { word => $_, count => $count{$_} } } @words ],
		distinct => $distinct,
		total    => $total,
		rows     => $row_count,
	};
}

# _wordcloud_link($back, $col, $word, $cloud_url) -> $url
#
# Purpose: The view URL that shows the rows containing one word, with the cloud
#          as that page's breadcrumb, so a click on a word is a drill-down.
# Note:    The URL is returned unescaped; the caller escapes it once for the
#          href it goes into, because HTML::TagCloud writes its input verbatim.
sub _wordcloud_link {
	my ($back, $col, $word, $cloud_url) = @_;
	my $sep = $back =~ /\?/ ? '&' : '?';

	return $back . $sep . 'f=' . _percent_encode("$col:contains:$word")
		. '&back2=' . _percent_encode($cloud_url)
		. '&back2_label=' . _percent_encode('Back to word cloud');
}

sub wordcloud_view ($self) {
	my $col       = $self->param('col') // '';
	my $_topn     = $self->param('topn');
	my $_minlen   = $self->param('minlen');
	my $back_raw  = $self->param('back');
	my $back      = Database::BI::Controller::Dashboard::_safe_back_url($back_raw) // '/';
	my $back2     = Database::BI::Controller::Dashboard::_safe_back_url($self->param('back2'));
	my $back2_lbl = $self->param('back2_label') // '';

	# A count that is absent or unreadable is the default, not a clamp of zero:
	# ?topn= with nothing after it must not silently show a single word.
	my $topn   = _wordcloud_option($_topn,   50, 1, 500);
	my $minlen = _wordcloud_option($_minlen,  3, 1, 64);

	return $self->render(text => 'Missing col= parameter', status => 400) unless length $col;

	my ($src, $records, $columns) = $self->_run_pipeline_source;
	return $self->render(text => 'Could not open data source', status => 404) unless defined $records;

	eval { ($records, $columns) = $self->_apply_calc_fields($records, $columns) };
	if ($@) { (my $e = $@) =~ s/ at \S+ line \d+\.?\n?$//; return $self->render(text => $e, status => 400) }

	return unless $self->_reduce_or_render(\$records, \$columns);

	my %col_set = map { $_ => 1 } @$columns;
	return $self->render(text => "Column not found: $col", status => 400) unless $col_set{$col};

	# One pass over the rows, shared with a canvas's word-cloud card so the page
	# and the card count the same way.
	my $cloud = _wordcloud_counts(
		$records, $col, $topn, $minlen, $self->param('stop'),
	);
	my @words      = map { $_->{word} } @{ $cloud->{words} };
	my %count      = map { $_->{word} => $_->{count} } @{ $cloud->{words} };
	my $distinct   = $cloud->{distinct};
	my $word_total = $cloud->{total};
	my $row_count  = $cloud->{rows};

	# A word links back to the rows that contain it, so the cloud is a way into
	# the data rather than a picture of it.  Only when the request names the page
	# it came from: a bare /wordcloud URL has no table to filter, and sending a
	# click to "/?f=..." would be a dead end.
	my $drill = (defined $back_raw && length $back_raw) ? 1 : 0;

	my $cloud_url = $self->req->url->path->to_string;
	my $qs        = $self->req->url->query->to_string;
	$cloud_url .= "?$qs" if length $qs;

	my @tags = map {
		{
			word  => Database::BI::Controller::Dashboard::_decode_cell($_),
			count => $count{$_},
			($drill ? (href => _wordcloud_link($back, $col, $_, $cloud_url)) : ()),
		}
	} @words;

	# The font size is the module's own logarithm of the count, so a word that
	# appears twice as often is one step bigger rather than twice as wide.
	require HTML::TagCloud;
	my $ranked = HTML::TagCloud->new(levels => 18);
	for my $tag (@tags) {
		my $name = xml_escape($tag->{word});
		if (defined $tag->{href}) {
			$ranked->add($name, xml_escape($tag->{href}), $tag->{count});
		}
		else {
			$ranked->add_static($name, $tag->{count});
		}
	}

	my $cloud_html = @tags ? $ranked->html_and_css(scalar @tags) : '';

	my ($source_url, $source_accessed) = $self->_url_attribution;
	my $title = "Words in $col";

	# The spec a canvas word-cloud card reads (_render_visual_html), so the
	# layout's New canvas / Add to existing canvas buttons save this cloud as
	# it is drawn, as they do for every other chart page.
	my $stop = $self->param('stop');
	my %chart_spec = (
		kind    => 'wordcloud',
		title   => $title,
		encode  => { col => $col },
		options => {
			topn   => $topn,
			minlen => $minlen,
			((defined $stop && length $stop) ? (stop => $stop) : ()),
		},
	);

	my ($platform, $language) = $self->_resolve_template;
	$self->render(
		handler         => 'tt',
		template        => "$platform/$language/wordcloud",
		format          => 'html',
		title           => $title,
		chart           => \%chart_spec,
		chart_json      => $self->_chart_json(\%chart_spec),
		cloud_html      => $cloud_html,
		words           => \@tags,
		col             => $col,
		topn            => $topn,
		minlen          => $minlen,
		drill           => $drill,
		distinct_words  => $distinct,
		word_total      => $word_total,
		row_count       => $row_count,
		back_url        => ($back2 // $back),
		back_label      => ($back2 ? ($back2_lbl || 'Back') : 'Back to table'),
		($back2 ? (back2_url => $back, back2_label => 'Back to table') : ()),
		source_url      => $source_url,
		source_accessed => $source_accessed,
		language        => $language,
	);
}

# ---------------------------------------------------------------------------
# Map  (GET /map)
#
# one route, one template, two ways for a row to get a
# position.  With lat= and lon= the columns already hold coordinates; with
# loc=<column> every distinct value of that column is geocoded once, by
# Database::BI::Model::Geocode.  Answers are remembered in one shared cache in
# the model store, keyed by the place rather than by the file or column that
# named it, so a second visit asks nothing and a second dataset naming the same
# place asks nothing either.  Everything before that - the pipeline, calculated
# fields and f= filters - is the same as every other visual, so a map shows the
# filtered, calculated view and not the raw table.
# ---------------------------------------------------------------------------


1;

__END__

=encoding utf8

=head1 NAME

Database::BI::Controller::Charts - chart pages

=head1 VERSION

0.028.0

=head1 DESCRIPTION

The chart pages: the line graph, pie, heat map, bar, scatter, stacked, combo, tree map, histogram and word cloud.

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
