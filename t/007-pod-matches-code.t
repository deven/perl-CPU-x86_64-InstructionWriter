#! /usr/bin/env perl
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/lib";
use Test::More;
use CPU::x86_64::InstructionWriter;

# Documentation checks.  Each one passes either by implementing what the POD
# describes or by correcting the POD.  For the label API the code is right and
# the POD is to be corrected: the methods are 'label' and 'get_label', and
# resolving is private.
my $class= 'CPU::x86_64::InstructionWriter';
my $file= $INC{'CPU/x86_64/InstructionWriter.pm'};
open my $fh, '<', $file or die "open $file: $!";
my $src= do { local $/; <$fh> };
my $pod= join "\n", $src =~ /^(=[a-z].*?^=cut$)/msg;

subtest documented_methods_exist => sub {
	my %mention= (
		(map +( $_ => qr/\b$_\b/ ), qw( align16 align32 align64 align128 bswap64 bswap32 bswap16 )),
		(map +( $_ => qr{L</$_>} ), qw( mark resolve )),
		new_label => qr/->new_label\b/,   # the example also has a variable named $new_label
	);
	for my $method (sort keys %mention) {
		ok( $pod !~ $mention{$method} || $class->can($method),
			"POD refers to '$method', which is a method of the class" );
	}
};

# Jumps take labels only.  A number is a label name, not an offset.
subtest jump_docs => sub {
	ok( $pod !~ /take either a numeric offset/, 'JMP section does not offer numeric offsets' );
	ok( $pod !~ /\(or 32-bit offset constant\)/, 'jmp($label) does not offer an offset constant' );
};

# STD sets the direction flag, which makes string instructions walk toward
# LOWER addresses; CLD clears it, for increasing addresses.
subtest direction_flag_docs => sub {
	my ($std)= $pod =~ /^=head2 std\s*\n(.*?)^=/ms;
	my ($cld)= $pod =~ /^=head2 cld\s*\n(.*?)^=/ms;
	ok( defined $std && defined $cld, 'found std and cld sections' );
	unlike( $std // '', qr/higher|increas/i, 'std is not described as iterating to higher addresses' );
	unlike( $cld // '', qr/lower|decreas/i,  'cld is not described as iterating to lower addresses' );
	ok( $pod !~ /->std\b[^\n]*increasing/, 'string-instruction example does not use std for increasing addresses' );
};

done_testing;
