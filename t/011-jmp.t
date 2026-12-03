#! /usr/bin/env perl
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/lib";
use TestASM qw( new_writer iterate_mem_addr_combos asm_ok asm_cases_ok unknown @r64 @r32 @r16 @r8 @r8h @immed64 @immed32 @immed16 @immed8 );
use Test::More;

subtest forward => sub {
	my (@asm, @out);
	my $label= 0;
	for my $op (qw( jmp je jne ja jae jb jbe jl jle jg jge js jns jo jno jpe jpo jrcxz loop loopz loopnz )) {
		++$label;
		my $asm= "$op label$label\nnop\nlabel$label: nop\n";
		my $writer= new_writer->$op("label$label")->nop->label("label$label")->nop;
		# Test far jumps for all but the CX conditional jumps which can only be 8-bit
		unless ($op =~ /cx|loop/) {
			$asm .= "$op far_label$label\n" . ("nop\n" x 128) . "far_label$label: nop\n";
			$writer->$op("far_label$label")->nop(128)->label("far_label$label")->nop;
		}
		push @asm, $asm;
		push @out, $writer->bytes;
	}
	asm_ok( \@out, \@asm, 'conditional jump' );
	done_testing;
};

subtest backward => sub {
	my (@asm, @out);
	my $label= 0;
	for my $op (qw( jmp je jne ja jae jb jbe jl jle jg jge js jns jo jno jpe jpo jrcxz loop loopz loopnz )) {
		++$label;
		my $asm= "label$label: nop\n$op label$label\n";
		my $writer= new_writer->label("label$label")->nop->$op("label$label");
		# Test far jumps for all but the CX conditional jumps which can only be 8-bit
		unless ($op =~ /cx|loop/) {
			$asm .= ("nop\n" x 128) . "$op label$label\n";
			$writer->nop(128)->$op("label$label")->bytes;
		}
		push @asm, $asm;
		push @out, $writer->bytes;
	}
	asm_ok( \@out, \@asm, 'conditional jump' );
	done_testing;
};

subtest jmp_abs_reg => sub {
	my (@asm, @out);
	for my $reg (@r64) {
		push @asm, "jmp $reg";
		push @out, new_writer->jmp_abs_reg($reg)->bytes;
	}
	asm_ok( \@out, \@asm, 'jmp REG' );
	
	done_testing;
};

subtest jmp_abs_mem => sub {
	my (@asm, @out);
	iterate_mem_addr_combos(
		\@asm, sub { "jmp $_[0]" },
		\@out, sub { new_writer->jmp_abs_mem([@_])->bytes }
	);
	asm_ok( \@out, \@asm, 'jmp [MEM...]' );
	
	done_testing;
};

# A number given to a jump is a label name, never an offset.  Names that are false in perl
# (0) have to work too.
subtest numeric_label_names => sub {
	asm_cases_ok([
		[ "jmp L0\nnop\nL0: jne L42\nnop\nL42: loop L0\nret", sub {
			new_writer->jmp(0)->nop->label(0)->jne(42)->nop->label(42)->loop(0)->ret->bytes;
		}],
	], 'labels named 0 and 42' );
	done_testing;
};

# jmp_rel takes a numeric offset from the end of the instruction and always emits the 5-byte
# rel32 form, like call_rel, so that the instruction has a fixed size and can be patched.
subtest jmp_rel => sub {
	asm_cases_ok([
		[ 'jmp near $+15',           sub { new_writer->jmp_rel(10)->bytes } ],
		[ 'jmp near $+5',            sub { new_writer->jmp_rel(0)->bytes } ],
		[ 'jmp near $',              sub { new_writer->jmp_rel(-5)->bytes } ],
		[ 'jmp near $+5+0x12345',    sub { new_writer->jmp_rel(0x12345)->bytes } ],
		[ 'jmp near $-0x12345',      sub { new_writer->jmp_rel(-0x12345 - 5)->bytes } ],
		# the offset may be bound later, as with call_rel
		[ 'jmp near $+15',           sub { my $ofs= unknown; my $w= new_writer->jmp_rel($ofs); $ofs->value(10); $w->bytes } ],
	], 'jmp_rel' );
	done_testing;
};

# A jump across an alignment directive can flip-flop: as a short jump the padding makes
# the target too far, as a long jump the padding shrinks and the target is close enough
# again.  Resolution must still terminate, and arrive at the same encoding NASM does.
# A writer aligns relative to its own start, so each case is a NASM section of its own,
# with NASM told not to pad between the sections.
subtest jump_over_align => sub {
	asm_cases_ok([
		[ "sectalign off\nsection .j1 align=1\njmp target\nalign 8\ntimes 122 nop\ntarget: ret", sub {
			local $SIG{ALRM}= sub { die "timed out after 2 seconds (resolve never converges)\n" };
			alarm 2;
			my $bytes= eval { new_writer->jmp('target')->align8->nop(122)->label('target')->ret->bytes };
			alarm 0;
			defined $bytes or die $@;
			$bytes;
		}],
		# more combinations of jumps and padding that have to settle
		[ "sectalign off\nsection .j2 align=1\njne target2\nalign 16\ntimes 120 nop\ntarget2: ret", sub {
			new_writer->jne('target2')->align(16)->nop(120)->label('target2')->ret->bytes;
		}],
		[ "sectalign off\nsection .j3 align=1\nback3: times 120 nop\nalign 8\nnop\njmp back3\nalign 8\nret", sub {
			new_writer->label('back3')->nop(120)->align8->nop->jmp('back3')->align8->ret->bytes;
		}],
		[ "sectalign off\nsection .j4 align=1\njmp t4\njmp t4\nalign 8\ntimes 121 nop\nt4: ret", sub {
			new_writer->jmp('t4')->jmp('t4')->align8->nop(121)->label('t4')->ret->bytes;
		}],
		[ "sectalign off\nsection .j5 align=1\nje t5\nalign 4\ntimes 124 nop\njne t5\nalign 4\nt5: ret", sub {
			new_writer->je('t5')->align4->nop(124)->jne('t5')->align4->label('t5')->ret->bytes;
		}],
	], 'jumps over alignment padding' );
	done_testing;
};

done_testing;
