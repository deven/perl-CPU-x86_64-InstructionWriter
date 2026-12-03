#! /usr/bin/env perl
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/lib";
use TestASM qw( new_writer iterate_mem_addr_combos asm_ok asm_cases_ok @r64 @r32 @r16 @r8 @r8h @immed32 @immed16 @immed8 );
use Test::More;

my @shift8=  (0, 1, 2, 4, 7);
my @shift16= (@shift8, 15, 16);
my @shift32= (@shift16, 30, 31);
my @shift64= (@shift32, 62, 63);

subtest shr_reg => \&shr_reg;
sub shr_reg {
	my (@asm, @out);
	for my $r1 (@r64) {
		for my $sh (@shift64) {
			push @asm, "shr $r1, $sh";
			push @out, new_writer->shr64_reg_imm($r1, $sh)->bytes;
		}
		push @asm, "shr $r1, cl";
		push @out, new_writer->shr64_reg_cl($r1)->bytes;
	}
	asm_ok( \@out, \@asm, 'shr64_reg' );
	
	@asm= (); @out= ();
	for my $r1 (@r32) {
		for my $sh (@shift32) {
			push @asm, "shr $r1, $sh";
			push @out, new_writer->shr32_reg_imm($r1, $sh)->bytes;
		}
		push @asm, "shr $r1, cl";
		push @out, new_writer->shr32_reg_cl($r1)->bytes;
	}
	asm_ok( \@out, \@asm, 'shr32_reg_imm' );
	
	@asm= (); @out= ();
	for my $r1 (@r16) {
		for my $sh (@shift16) {
			push @asm, "shr $r1, $sh";
			push @out, new_writer->shr16_reg_imm($r1, $sh)->bytes;
		}
		push @asm, "shr $r1, cl";
		push @out, new_writer->shr16_reg_cl($r1)->bytes;
	}
	asm_ok( \@out, \@asm, 'shr16_reg_imm' );
	
	@asm= (); @out= ();
	for my $r1 (@r8, @r8h) {
		for my $sh (@shift8) {
			push @asm, "shr $r1, $sh";
			push @out, new_writer->shr8_reg_imm($r1, $sh)->bytes;
		}
		push @asm, "shr $r1, cl";
		push @out, new_writer->shr8_reg_cl($r1)->bytes;
	}
	asm_ok( \@out, \@asm, 'shr8_reg_imm' );
	
	done_testing;
}

subtest shr_mem => \&shr_mem;
sub shr_mem {
	my (@asm, @out);
	for my $sh (@shift8) {
		iterate_mem_addr_combos(
			\@asm, sub { "shr qword $_[0], $sh" },
			\@out, sub { new_writer->shr64_mem_imm([@_], $sh)->bytes }
		);
	}
	iterate_mem_addr_combos(
		\@asm, sub { "shr qword $_[0], cl" },
		\@out, sub { new_writer->shr64_mem_cl([@_])->bytes }
	);
	asm_ok( \@out, \@asm, 'shr64_mem_imm' );
	
	@asm= (); @out= ();
	for my $sh (@shift8) {
		iterate_mem_addr_combos(
			\@asm, sub { "shr dword $_[0], $sh" },
			\@out, sub { new_writer->shr32_mem_imm([@_], $sh)->bytes }
		);
	}
	iterate_mem_addr_combos(
		\@asm, sub { "shr dword $_[0], cl" },
		\@out, sub { new_writer->shr32_mem_cl([@_])->bytes }
	);
	asm_ok( \@out, \@asm, 'shr32_mem_imm' );
	
	@asm= (); @out= ();
	for my $sh (@shift8) {
		iterate_mem_addr_combos(
			\@asm, sub { "shr word $_[0], $sh" },
			\@out, sub { new_writer->shr16_mem_imm([@_], $sh)->bytes }
		);
	}
	iterate_mem_addr_combos(
		\@asm, sub { "shr word $_[0], cl" },
		\@out, sub { new_writer->shr16_mem_cl([@_])->bytes }
	);
	asm_ok( \@out, \@asm, 'shr16_mem_imm' );
	
	@asm= (); @out= ();
	for my $sh (@shift8) {
		iterate_mem_addr_combos(
			\@asm, sub { "shr byte $_[0], $sh" },
			\@out, sub { new_writer->shr8_mem_imm([@_], $sh)->bytes }
		);
	}
	iterate_mem_addr_combos(
		\@asm, sub { "shr byte $_[0], cl" },
		\@out, sub { new_writer->shr8_mem_cl([@_])->bytes }
	);
	asm_ok( \@out, \@asm, 'shr8_mem_imm' );
	
	done_testing;
}

subtest shl_reg => \&shl_reg;
sub shl_reg {
	my (@asm, @out);
	for my $r1 (@r64) {
		for my $sh (@shift64) {
			push @asm, "shl $r1, $sh";
			push @out, new_writer->shl64_reg_imm($r1, $sh)->bytes;
		}
		push @asm, "shl $r1, cl";
		push @out, new_writer->shl64_reg_cl($r1)->bytes;
	}
	asm_ok( \@out, \@asm, 'shl64_reg' );
	
	@asm= (); @out= ();
	for my $r1 (@r32) {
		for my $sh (@shift32) {
			push @asm, "shl $r1, $sh";
			push @out, new_writer->shl32_reg_imm($r1, $sh)->bytes;
		}
		push @asm, "shl $r1, cl";
		push @out, new_writer->shl32_reg_cl($r1)->bytes;
	}
	asm_ok( \@out, \@asm, 'shl32_reg_imm' );
	
	@asm= (); @out= ();
	for my $r1 (@r16) {
		for my $sh (@shift16) {
			push @asm, "shl $r1, $sh";
			push @out, new_writer->shl16_reg_imm($r1, $sh)->bytes;
		}
		push @asm, "shl $r1, cl";
		push @out, new_writer->shl16_reg_cl($r1)->bytes;
	}
	asm_ok( \@out, \@asm, 'shl16_reg_imm' );
	
	@asm= (); @out= ();
	for my $r1 (@r8, @r8h) {
		for my $sh (@shift8) {
			push @asm, "shl $r1, $sh";
			push @out, new_writer->shl8_reg_imm($r1, $sh)->bytes;
		}
		push @asm, "shl $r1, cl";
		push @out, new_writer->shl8_reg_cl($r1)->bytes;
	}
	asm_ok( \@out, \@asm, 'shl8_reg_imm' );
	
	done_testing;
}

subtest shl_mem => \&shl_mem;
sub shl_mem {
	my (@asm, @out);
	for my $sh (@shift8) {
		iterate_mem_addr_combos(
			\@asm, sub { "shl qword $_[0], $sh" },
			\@out, sub { new_writer->shl64_mem_imm([@_], $sh)->bytes }
		);
	}
	iterate_mem_addr_combos(
		\@asm, sub { "shl qword $_[0], cl" },
		\@out, sub { new_writer->shl64_mem_cl([@_])->bytes }
	);
	asm_ok( \@out, \@asm, 'shl64_mem_imm' );
	
	@asm= (); @out= ();
	for my $sh (@shift8) {
		iterate_mem_addr_combos(
			\@asm, sub { "shl dword $_[0], $sh" },
			\@out, sub { new_writer->shl32_mem_imm([@_], $sh)->bytes }
		);
	}
	iterate_mem_addr_combos(
		\@asm, sub { "shl dword $_[0], cl" },
		\@out, sub { new_writer->shl32_mem_cl([@_])->bytes }
	);
	asm_ok( \@out, \@asm, 'shl32_mem_imm' );
	
	@asm= (); @out= ();
	for my $sh (@shift8) {
		iterate_mem_addr_combos(
			\@asm, sub { "shl word $_[0], $sh" },
			\@out, sub { new_writer->shl16_mem_imm([@_], $sh)->bytes }
		);
	}
	iterate_mem_addr_combos(
		\@asm, sub { "shl word $_[0], cl" },
		\@out, sub { new_writer->shl16_mem_cl([@_])->bytes }
	);
	asm_ok( \@out, \@asm, 'shl16_mem_imm' );
	
	@asm= (); @out= ();
	for my $sh (@shift8) {
		iterate_mem_addr_combos(
			\@asm, sub { "shl byte $_[0], $sh" },
			\@out, sub { new_writer->shl8_mem_imm([@_], $sh)->bytes }
		);
	}
	iterate_mem_addr_combos(
		\@asm, sub { "shl byte $_[0], cl" },
		\@out, sub { new_writer->shl8_mem_cl([@_])->bytes }
	);
	asm_ok( \@out, \@asm, 'shl8_mem_imm' );
	
	done_testing;
}

subtest sar_reg => \&sar_reg;
sub sar_reg {
	my (@asm, @out);
	for my $r1 (@r64) {
		for my $sh (@shift64) {
			push @asm, "sar $r1, $sh";
			push @out, new_writer->sar64_reg_imm($r1, $sh)->bytes;
		}
		push @asm, "sar $r1, cl";
		push @out, new_writer->sar64_reg_cl($r1)->bytes;
	}
	asm_ok( \@out, \@asm, 'sar64_reg' );
	
	@asm= (); @out= ();
	for my $r1 (@r32) {
		for my $sh (@shift32) {
			push @asm, "sar $r1, $sh";
			push @out, new_writer->sar32_reg_imm($r1, $sh)->bytes;
		}
		push @asm, "sar $r1, cl";
		push @out, new_writer->sar32_reg_cl($r1)->bytes;
	}
	asm_ok( \@out, \@asm, 'sar32_reg_imm' );
	
	@asm= (); @out= ();
	for my $r1 (@r16) {
		for my $sh (@shift16) {
			push @asm, "sar $r1, $sh";
			push @out, new_writer->sar16_reg_imm($r1, $sh)->bytes;
		}
		push @asm, "sar $r1, cl";
		push @out, new_writer->sar16_reg_cl($r1)->bytes;
	}
	asm_ok( \@out, \@asm, 'sar16_reg_imm' );
	
	@asm= (); @out= ();
	for my $r1 (@r8, @r8h) {
		for my $sh (@shift8) {
			push @asm, "sar $r1, $sh";
			push @out, new_writer->sar8_reg_imm($r1, $sh)->bytes;
		}
		push @asm, "sar $r1, cl";
		push @out, new_writer->sar8_reg_cl($r1)->bytes;
	}
	asm_ok( \@out, \@asm, 'sar8_reg_imm' );
	
	done_testing;
}

subtest sar_mem => \&sar_mem;
sub sar_mem {
	my (@asm, @out);
	for my $sh (@shift8) {
		iterate_mem_addr_combos(
			\@asm, sub { "sar qword $_[0], $sh" },
			\@out, sub { new_writer->sar64_mem_imm([@_], $sh)->bytes }
		);
	}
	iterate_mem_addr_combos(
		\@asm, sub { "sar qword $_[0], cl" },
		\@out, sub { new_writer->sar64_mem_cl([@_])->bytes }
	);
	asm_ok( \@out, \@asm, 'sar64_mem_imm' );
	
	@asm= (); @out= ();
	for my $sh (@shift8) {
		iterate_mem_addr_combos(
			\@asm, sub { "sar dword $_[0], $sh" },
			\@out, sub { new_writer->sar32_mem_imm([@_], $sh)->bytes }
		);
	}
	iterate_mem_addr_combos(
		\@asm, sub { "sar dword $_[0], cl" },
		\@out, sub { new_writer->sar32_mem_cl([@_])->bytes }
	);
	asm_ok( \@out, \@asm, 'sar32_mem_imm' );
	
	@asm= (); @out= ();
	for my $sh (@shift8) {
		iterate_mem_addr_combos(
			\@asm, sub { "sar word $_[0], $sh" },
			\@out, sub { new_writer->sar16_mem_imm([@_], $sh)->bytes }
		);
	}
	iterate_mem_addr_combos(
		\@asm, sub { "sar word $_[0], cl" },
		\@out, sub { new_writer->sar16_mem_cl([@_])->bytes }
	);
	asm_ok( \@out, \@asm, 'sar16_mem_imm' );
	
	@asm= (); @out= ();
	for my $sh (@shift8) {
		iterate_mem_addr_combos(
			\@asm, sub { "sar byte $_[0], $sh" },
			\@out, sub { new_writer->sar8_mem_imm([@_], $sh)->bytes }
		);
	}
	iterate_mem_addr_combos(
		\@asm, sub { "sar byte $_[0], cl" },
		\@out, sub { new_writer->sar8_mem_cl([@_])->bytes }
	);
	asm_ok( \@out, \@asm, 'sar8_mem_imm' );
	
	done_testing;
}

# The generic shift methods must be able to reach the shift-by-CL variants.  The dispatcher
# looks for NN_reg_reg / NN_mem_reg, so those exist as trampolines that accept only the CL
# register as the shift count.
subtest shift_by_cl => sub {
	my @cases;
	for my $op (qw( shl shr sar )) {
		for ([ 64 => 'rax', 'r12' ], [ 32 => 'eax', 'r12d' ], [ 16 => 'ax', 'r12w' ], [ 8 => 'al', 'r12b' ]) {
			my ($bits, @regs)= @$_;
			my $method= "$op${bits}_reg_reg";
			for my $reg (@regs) {
				push @cases, [ "$op $reg, cl", sub { new_writer->$op($reg, 'cl')->bytes } ];
				push @cases, [ "$op $reg, cl", sub { new_writer->$method($reg, 'CL')->bytes } ];
			}
		}
		for ([ 64 => 'qword' ], [ 32 => 'dword' ], [ 16 => 'word' ], [ 8 => 'byte' ]) {
			my ($bits, $size)= @$_;
			push @cases, [ "$op $size [rbx+8], cl", sub { new_writer->$op(['rbx', 8], 'cl', $bits)->bytes } ];
		}
	}
	asm_cases_ok( \@cases, "shl/shr/sar(reg, 'cl') and (mem, 'cl', bits)" );

	# Any other register as the shift count is an error
	for my $op (qw( shl shr sar )) {
		for my $count (qw( dl ch cx ecx rcx )) {
			my $bytes= eval { new_writer->$op('rax', $count)->bytes };
			ok( !defined $bytes, "$op('rax', '$count') is rejected" );
		}
		# With a memory operand the width must be given: it can't be taken from CL.
		# NASM rejects "shl [rbx+8], cl" with "operation size not specified".
		my $bytes= eval { new_writer->$op(['rbx', 8], 'cl')->bytes };
		ok( !defined $bytes, "$op(mem, 'cl') without a bit width is rejected" );
	}
	done_testing;
};

subtest rotate => sub {
	my @widths= (
		[ 64, 'qword', \@r64, [ 1, 2, 63 ] ], [ 32, 'dword', \@r32, [ 1, 2, 31 ] ],
		[ 16, 'word',  \@r16, [ 1, 2, 15 ] ], [ 8,  'byte',  \@r8,  [ 1, 2, 7  ] ],
	);
	my (@asm, @out);
	for my $op (qw( rol ror rcl rcr )) {
		for (@widths) {
			my ($bits, $size, $regs, $counts)= @$_;
			my ($reg_imm, $mem_imm, $reg_cl, $mem_cl)= map "$op${bits}_$_", qw( reg_imm mem_imm reg_cl mem_cl );
			for my $reg (@$regs) {
				for my $count (@$counts) {
					push @asm, "$op $reg, $count";
					push @out, new_writer->$reg_imm($reg, $count)->bytes;
				}
				push @asm, "$op $reg, cl";
				push @out, new_writer->$reg_cl($reg)->bytes;
			}
			for my $count (1, 5) {
				iterate_mem_addr_combos(
					\@asm, sub { "$op $size $_[0], $count" },
					\@out, sub { new_writer->$mem_imm([@_], $count)->bytes }
				);
			}
			iterate_mem_addr_combos(
				\@asm, sub { "$op $size $_[0], cl" },
				\@out, sub { new_writer->$mem_cl([@_])->bytes }
			);
		}
	}
	asm_ok( \@out, \@asm, 'rolNN, rorNN, rclNN, rcrNN: reg_imm, mem_imm, reg_cl, mem_cl' );

	@asm= (); @out= ();
	push @asm, "rol rax, 5\nror r12d, 1\nrcl word [rbx+8], 3\nrcr byte [rbx+8], 1";
	push @out, new_writer->rol('rax', 5)->ror('r12d', 1)->rcl(['rbx', 8], 3, 16)->rcr(['rbx', 8], 1, 8)->bytes;
	# the generic methods take their count from CL as well
	for my $op (qw( rol ror rcl rcr )) {
		push @asm, "$op rax, cl\n$op r12b, cl\n$op dword [rbx+8], cl";
		push @out, new_writer->$op('rax', 'cl')->$op('r12b', 'CL')->$op(['rbx', 8], 'cl', 32)->bytes;
	}
	asm_ok( \@out, \@asm, 'rol, ror, rcl, rcr' );
	for my $op (qw( rol ror rcl rcr )) {
		ok( !eval { new_writer->$op('rax', 'dl')->bytes; 1 }, "$op('rax', 'dl') is rejected" );
		ok( !eval { new_writer->$op(['rbx', 8], 'cl')->bytes; 1 }, "$op(mem, 'cl') without a bit width is rejected" );
	}
	done_testing;
};

done_testing;
