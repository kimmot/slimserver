package Slim::Formats::SACD;

# Lyrion Music Server Copyright 2024-2026 Lyrion Community.
# This program is free software; you can redistribute it and/or
# modify it under the terms of the GNU General Public License,
# version 2.

=head1 NAME

Slim::Formats::SACD

=head1 SYNOPSIS

my $tags = Slim::Formats::SACD->getTag( $filename );

=head1 DESCRIPTION

Read audio information and metadata from SACD ISO images, merging optional
sidecar CUE sheet metadata with higher priority than embedded ISO metadata.

=cut

use strict;
use base qw(Slim::Formats);

use Audio::Scan;
use File::Basename qw(dirname);
use File::Slurp qw(read_file);

use Slim::Formats::Playlists::CUE;
use Slim::Utils::Log;
use Slim::Utils::Misc;

my $log = logger('formats.audio');

# Set locally by Slim::Formats::Playlists::CUE when scanning an external CUE
# file so getTag() returns disc-level metadata without creating duplicate
# virtual tracks in the database.
our $NO_VIRTUAL_TRACKS = 0;

my %tagMapping = (
	'DISCNUMBER' => 'DISC',
	'DISCTOTAL'  => 'DISCC',
	'TOTALDISCS' => 'DISCC',
);

=head2 getTag( $filename, [ $anchor ] )

Extract and return audio information and metadata for an SACD ISO file.
Creates virtual tracks for each track in the ISO (or in a sidecar CUE sheet,
if present alongside the ISO, where CUE metadata takes precedence over ISO
metadata).

=cut

sub getTag {
	my $class  = shift;
	my $file   = shift || return {};
	my $anchor = shift || '';

	my $s = Audio::Scan->scan($file);
	return unless $s && $s->{info} && $s->{info}->{song_length_ms};

	my $baseTags = $class->_extractBaseTags($s);
	my $isoTracks = $class->_extractIsoTracks($s, $baseTags, $file);

	# Look for a sidecar CUE file alongside the ISO (CUE takes priority over ISO)
	my $cueFile = $NO_VIRTUAL_TRACKS ? undef : $class->_findSidecarCue($file);
	my $tracks;

	if ($cueFile) {
		$tracks = $class->_parseAndMergeSidecarCue($file, $cueFile, $baseTags, $isoTracks);
	}

	$tracks ||= $isoTracks;

	if (!$tracks || !scalar keys %$tracks) {
		return $baseTags;
	}

	# When called from external CUE scanner, return disc-level tags without
	# modifying the database or forcing CT => 'sec'.
	if ($NO_VIRTUAL_TRACKS) {
		$baseTags->{TITLE} ||= $baseTags->{ALBUM} if defined $baseTags->{ALBUM};
		return $baseTags;
	}

	# Mark the bare ISO container as an embedded-cue playlist (parallel to FLAC 'fec')
	$baseTags->{CT}    = 'sec';
	$baseTags->{AUDIO} = 0;
	$baseTags->{TITLE} = $tracks->{1}->{ALBUM} || $baseTags->{ALBUM};

	my $fileurl  = Slim::Utils::Misc::fileURLFromPath($file);
	my $matchurl = $anchor ? "$fileurl#$anchor" : '';
	my $fileage  = (stat($file))[9];
	my $filesize = $baseTags->{SIZE};

	my $rs = eval { Slim::Schema->rs('Track') };
	my $matchedTrack;

	for my $key (sort { $a <=> $b } keys %$tracks) {
		my $track = $tracks->{$key};

		next unless exists $track->{URI};

		$track->{AGE}          = $fileage;
		$track->{FS}           = $filesize;
		$track->{VIRTUAL}      = 1;
		$track->{CONTENT_TYPE} = 'sacd';
		$track->{AUDIO}        = 1;
		$track->{TITLE}        = sprintf('Track %02d', $track->{TRACKNUM} || $key)
			unless defined $track->{TITLE} && $track->{TITLE} ne '';

		Slim::Formats::sanitizeTagValues($track, $file);
		Slim::Formats::Playlists::CUE->processAnchor($track);

		if ($rs) {
			$rs->updateOrCreate({
				url        => $track->{URI},
				attributes => $track,
				readTags   => 0,
			});
		}

		if ($matchurl && $track->{URI} eq $matchurl) {
			$matchedTrack = $track;
		}
	}

	return $matchedTrack if $matchedTrack;

	return $baseTags;
}

=head2 mergeCueTracks( $isoPath, $cueTracks )

Fill in any missing per-track and disc-level metadata on tracks parsed from an
external CUE sheet using the referenced SACD ISO image as a lower-priority
fallback (CUE metadata always takes precedence).

=cut

sub mergeCueTracks {
	my ($class, $isoPath, $cueTracks) = @_;

	return unless $isoPath && ref $cueTracks eq 'HASH' && scalar keys %$cueTracks;

	my $s = Audio::Scan->scan($isoPath);
	return unless $s && $s->{info} && $s->{info}->{song_length_ms};

	my $baseTags  = $class->_extractBaseTags($s);
	my $isoTracks = $class->_extractIsoTracks($s, $baseTags, $isoPath);

	for my $num (keys %$cueTracks) {
		my $cueTrack = $cueTracks->{$num};
		next unless ref $cueTrack eq 'HASH';

		if (my $isoTrack = $isoTracks->{$num}) {
			$class->mergeIsoTrackFallback($isoTrack, $cueTrack);
		}
		$class->mergeIsoTrackFallback($baseTags, $cueTrack);
	}
}

=head2 mergeIsoTrackFallback( $isoTrack, $cueTrack )

Merge per-track ISO metadata into a CUE track hash without overwriting any
fields already specified by the CUE sheet (CUE has higher priority).

=cut

sub mergeIsoTrackFallback {
	my ($class, $isoTrack, $cueTrack) = @_;

	return unless ref $isoTrack eq 'HASH' && ref $cueTrack eq 'HASH';

	for my $key (qw(
		TITLE ARTIST ALBUM ALBUMARTIST COMPOSER ARRANGER COMMENT
		GENRE YEAR DATE DISC DISCC DISCSUBTITLE PUBLISHER COPYRIGHT
		CATALOG ISRC
	)) {
		if (defined $isoTrack->{$key} && $isoTrack->{$key} ne ''
			&& (!defined $cueTrack->{$key} || $cueTrack->{$key} eq '')
		) {
			$cueTrack->{$key} = $isoTrack->{$key};
		}
	}
}

sub doTagMapping {
	my ($class, $tags) = @_;

	while (my ($old, $new) = each %tagMapping) {
		if (exists $tags->{$old}) {
			$tags->{$new} = delete $tags->{$old} unless defined $tags->{$new};
		}
	}

	if (defined $tags->{SONGWRITER} && !defined $tags->{COMPOSER}) {
		$tags->{COMPOSER} = delete $tags->{SONGWRITER};
	}

	if (defined $tags->{DATE} && !defined $tags->{YEAR}) {
		$tags->{YEAR} = Slim::Formats->sanitizeYearTag($tags->{DATE});
	}
	elsif (defined $tags->{YEAR}) {
		$tags->{YEAR} = Slim::Formats->sanitizeYearTag($tags->{YEAR});
	}
}

sub _extractBaseTags {
	my ($class, $s) = @_;

	my $info = $s->{info};
	my $raw  = $s->{tags} || {};
	my %tags;

	for my $k (keys %$raw) {
		$tags{$k} = $raw->{$k};
	}

	$tags{SIZE}       = $info->{audio_size} || $info->{file_size};
	$tags{SECS}       = $info->{song_length_ms} / 1000;
	$tags{RATE}       = $info->{samplerate};
	$tags{CHANNELS}   = $info->{channels};
	$tags{SAMPLESIZE} = 1;
	$tags{LOSSLESS}   = 1;
	$tags{BITRATE}    = $info->{bitrate} if $info->{bitrate};

	$class->doTagMapping(\%tags);

	return \%tags;
}

sub _extractIsoTracks {
	my ($class, $s, $baseTags, $file) = @_;

	my $rawTracks = $s->{info}->{tracks};
	return {} unless ref $rawTracks eq 'ARRAY' && scalar @$rawTracks;

	my $fileurl = Slim::Utils::Misc::fileURLFromPath($file);
	my $totalSecs = $baseTags->{SECS};
	my %tracks;

	for my $i (0 .. $#$rawTracks) {
		my $raw = $rawTracks->[$i];
		my $num = $raw->{TRACKNUM} || ($i + 1);

		my $start = defined $raw->{START} ? $raw->{START} : 0;
		my $end   = defined $raw->{END}   ? $raw->{END}   : $totalSecs;

		if ($end <= $start && $i < $#$rawTracks && defined $rawTracks->[$i + 1]->{START}) {
			$end = $rawTracks->[$i + 1]->{START};
		}
		if ($end <= $start) {
			$end = $totalSecs;
		}

		my %track = (
			%$baseTags,
			TRACKNUM     => $num,
			START        => $start,
			END          => $end,
			SECS         => $totalSecs,
			FILENAME     => $fileurl,
			URI          => "$fileurl#$start-$end",
			CONTENT_TYPE => 'sacd',
			AUDIO        => 1,
		);

		for my $field (qw(TITLE ARTIST COMPOSER SONGWRITER ARRANGER COMMENT ISRC GENRE)) {
			if (defined $raw->{$field} && $raw->{$field} ne '') {
				$track{$field} = $raw->{$field};
			}
		}

		$class->doTagMapping(\%track);

		$tracks{$num} = \%track;
	}

	return \%tracks;
}

sub _findSidecarCue {
	my ($class, $file) = @_;

	my @candidates;

	(my $base = $file) =~ s/\.iso$//i;
	push @candidates, "$base.cue", "$base.CUE", "$file.cue", "$file.CUE";

	for my $candidate (@candidates) {
		if (-f $candidate && -r $candidate) {
			main::INFOLOG && $log->is_info && $log->info("Found sidecar CUE sheet for SACD ISO: $candidate");
			return $candidate;
		}
	}

	return undef;
}

sub _parseAndMergeSidecarCue {
	my ($class, $file, $cueFile, $baseTags, $isoTracks) = @_;

	my @lines = eval { read_file($cueFile) };
	if ($@ || !@lines) {
		$log->warn("Unable to read sidecar CUE file [$cueFile]: $@");
		return undef;
	}

	push @lines, "    REM END " . $baseTags->{SECS};

	my $cueTracks = Slim::Formats::Playlists::CUE->parse(\@lines, dirname($file), $file);
	return undef unless $cueTracks && scalar keys %$cueTracks;

	# Merge ISO audio info + ISO disc tags + ISO track tags underneath CUE tags (CUE wins)
	for my $num (sort { $a <=> $b } keys %$cueTracks) {
		my $cueTrack = $cueTracks->{$num};
		my $isoTrack = $isoTracks->{$num};

		# Always carry over audio technical info from ISO
		for my $infoKey (qw(SIZE RATE CHANNELS SAMPLESIZE LOSSLESS BITRATE)) {
			$cueTrack->{$infoKey} = $baseTags->{$infoKey}
				if defined $baseTags->{$infoKey} && !defined $cueTrack->{$infoKey};
		}

		# Ensure SECS is total file duration prior to processAnchor()
		$cueTrack->{SECS} = $baseTags->{SECS};
		$cueTrack->{CONTENT_TYPE} = 'sacd';
		$cueTrack->{AUDIO} = 1;

		# Per-track ISO metadata as lower-priority fallback
		$class->mergeIsoTrackFallback($isoTrack, $cueTrack) if $isoTrack;

		# Disc-level ISO metadata as lowest-priority fallback
		$class->mergeIsoTrackFallback($baseTags, $cueTrack);

		$class->doTagMapping($cueTrack);
	}

	# Reflect CUE-overridden album metadata on baseTags as well
	if (my $first = $cueTracks->{1}) {
		for my $k (qw(ALBUM ALBUMARTIST ARTIST YEAR GENRE DISC DISCC CATALOG)) {
			$baseTags->{$k} = $first->{$k} if defined $first->{$k} && $first->{$k} ne '';
		}
	}

	return $cueTracks;
}

sub canSeek { 1 }

1;

__END__
