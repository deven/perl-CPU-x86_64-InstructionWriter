#! /usr/bin/env perl
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/lib";
use TestASM qw( new_writer asm_ok asm_cases_ok iterate_mem_addr_combos unknown @r64 @r32 @r16 @r8 @r8h @immed64 @immed32 @immed16 @immed8 );
use Test::More;

	my (@asm, @out);
	for my $r1 (@r64) {
		push @asm, "div $r1";
		push @out, new_writer->div64_reg($r1)->bytes;
		push @asm, "idiv $r1";
		push @out, new_writer->idiv64_reg($r1)->bytes;
	}
	iterate_mem_addr_combos(
		\@asm, sub { "div qword $_[0]" },
		\@out, sub { new_writer->div64_mem([@_])->bytes }
	);
	iterate_mem_addr_combos(
		\@asm, sub { "idiv qword $_[0]" },
		\@out, sub { new_writer->idiv64_mem([@_])->bytes }
	);
	asm_ok(\@out, \@asm, 'div64');

	@asm= (); @out= ();
	for my $r1 (@r32) {
		push @asm, "div $r1";
		push @out, new_writer->div32_reg($r1)->bytes;
		push @asm, "idiv $r1";
		push @out, new_writer->idiv32_reg($r1)->bytes;
	}
	iterate_mem_addr_combos(
		\@asm, sub { "div dword $_[0]" },
		\@out, sub { new_writer->div32_mem([@_])->bytes }
	);
	iterate_mem_addr_combos(
		\@asm, sub { "idiv dword $_[0]" },
		\@out, sub { new_writer->idiv32_mem([@_])->bytes }
	);
	asm_ok(\@out, \@asm, 'div32');

	@asm= (); @out= ();
	for my $r1 (@r16) {
		push @asm, "div $r1";
		push @out, new_writer->div16_reg($r1)->bytes;
		push @asm, "idiv $r1";
		push @out, new_writer->idiv16_reg($r1)->bytes;
	}
	iterate_mem_addr_combos(
		\@asm, sub { "div word $_[0]" },
		\@out, sub { new_writer->div16_mem([@_])->bytes }
	);
	iterate_mem_addr_combos(
		\@asm, sub { "idiv word $_[0]" },
		\@out, sub { new_writer->idiv16_mem([@_])->bytes }
	);
	asm_ok(\@out, \@asm, 'div16');

	@asm= (); @out= ();
	for my $r1 (@r8) {
		push @asm, "div $r1";
		push @out, new_writer->div8_reg($r1)->bytes;
		push @asm, "idiv $r1";
		push @out, new_writer->idiv8_reg($r1)->bytes;
	}
	iterate_mem_addr_combos(
		\@asm, sub { "div byte $_[0]" },
		\@out, sub { new_writer->div8_mem([@_])->bytes }
	);
	iterate_mem_addr_combos(
		\@asm, sub { "idiv byte $_[0]" },
		\@out, sub { new_writer->idiv8_mem([@_])->bytes }
	);
	asm_ok(\@out, \@asm, 'div8');
	
subtest sign_extend => \&sign_extend;
sub sign_extend {
	@asm= (); @out= ();
	for (qw( cbw cwde cdqe cwd cdq cqo )) {
		push @asm, $_;
		push @out, new_writer->$_()->bytes;
	}
	asm_ok(\@out, \@asm, 'sign-extend for div');
}

# MUL and IMUL follow the same pattern as DIV and IDIV: NN_reg and NN_mem for each width,
# plus a generic method.  Unsigned MUL is opcode F7 /4 (F6 /4 for 8-bit); F7 /5 is the
# signed one-operand IMUL.
subtest mul_imul => sub {
	my @cases;
	for ([ 64 => 'qword', \@r64 ], [ 32 => 'dword', \@r32 ], [ 16 => 'word', \@r16 ], [ 8 => 'byte', \@r8 ]) {
		my ($bits, $size, $regs)= @$_;
		for my $op (qw( mul imul )) {
			my ($reg_method, $mem_method)= ("$op${bits}_reg", "$op${bits}_mem");
			for my $reg (@$regs) {
				push @cases, [ "$op $reg", sub { new_writer->$reg_method($reg)->bytes } ];
			}
			my (@asm, @code);
			iterate_mem_addr_combos(
				\@asm,  sub { "$op $size $_[0]" },
				\@code, sub { my @mem= @_; sub { new_writer->$mem_method([@mem])->bytes } }
			);
			push @cases, map [ $asm[$_], $code[$_] ], 0..$#asm;
		}
	}
	push @cases,
		[ "mul rbx",            sub { new_writer->mul('rbx')->bytes } ],
		[ "mul r12b",           sub { new_writer->mul('r12b')->bytes } ],
		[ "mul dword [rbx+8]",  sub { new_writer->mul(['rbx', 8], 32)->bytes } ],
		[ "imul rbx",           sub { new_writer->imul('rbx')->bytes } ],
		[ "imul r12w",          sub { new_writer->imul('r12w')->bytes } ];
	asm_cases_ok( \@cases, 'mulNN_reg, mulNN_mem, imulNN_reg, imulNN_mem, mul, imul' );
	done_testing;
};

# The names that exist today.  They are unsigned multiplies, so must match NASM's "mul".
subtest mul_dxax => sub {
	my @cases;
	for ([ mul64_dxax_reg => \@r64 ], [ mul32_dxax_reg => \@r32 ], [ mul16_dxax_reg => \@r16 ], [ mul8_ax_reg => \@r8 ]) {
		my ($method, $regs)= @$_;
		for my $reg (@$regs) {
			push @cases, [ "mul $reg", sub { new_writer->$method($reg)->bytes } ];
		}
	}
	asm_cases_ok( \@cases, 'mulNN_dxax_reg, mul8_ax_reg' );
	done_testing;
};

# IMUL also has two- and three-operand forms, for 64, 32 and 16 bits.  Their names follow
# the pattern the generic dispatcher builds: NN_reg_reg, NN_reg_mem, NN_reg_reg_imm,
# NN_reg_mem_imm.  The immediate uses the 8-bit form when it fits.
subtest imul_multi_operand => sub {
	my @cases;
	for ([ 64 => [qw( rax rcx r12 r13 )] ], [ 32 => [qw( eax ecx r12d r13d )] ], [ 16 => [qw( ax cx r12w r13w )] ]) {
		my ($bits, $regs)= @$_;
		my ($rr, $rm, $rri, $rmi)= map "imul$bits$_", qw( _reg_reg _reg_mem _reg_reg_imm _reg_mem_imm );
		my @imm= (1, -1, 0x7F, -0x80, 0x80, $bits == 16? (0x7FFF, -0x8000) : (0x7FFFFFFF, -0x80000000));
		for my $dst (@$regs) {
			for my $src (@$regs) {
				push @cases, [ "imul $dst, $src", sub { new_writer->$rr($dst, $src)->bytes } ];
				for my $imm (@imm) {
					push @cases, [ "imul $dst, $src, $imm", sub { new_writer->$rri($dst, $src, $imm)->bytes } ];
				}
			}
		}
		for my $reg (@$regs[1, 3]) {
			for ([ '', $rm ], [ ', 5', $rmi, 5 ], [ ', 1000', $rmi, 1000 ]) {
				my ($suffix, $method, @imm_arg)= @$_;
				my (@asm, @code);
				iterate_mem_addr_combos(
					\@asm,  sub { "imul $reg, $_[0]$suffix" },
					\@code, sub { my @mem= @_; sub { new_writer->$method($reg, [@mem], @imm_arg)->bytes } }
				);
				push @cases, map [ $asm[$_], $code[$_] ], 0..$#asm;
			}
		}
	}
	push @cases,
		[ "imul rax, rbx",            sub { new_writer->imul('rax', 'rbx')->bytes } ],
		[ "imul rax, [rbx+8]",        sub { new_writer->imul('rax', ['rbx', 8])->bytes } ],
		[ "imul rax, rbx, 5",         sub { new_writer->imul('rax', 'rbx', 5)->bytes } ],
		[ "imul r12d, [rbx+8], 1000", sub { new_writer->imul('r12d', ['rbx', 8], 1000)->bytes } ],
		# an unsigned immediate with the top bit set is the same bits as a negative one
		[ "imul eax, ecx, 0xFFFFFF80\nimul eax, ecx, 0x80000000\nimul ax, cx, 0xFF80\nimul ax, cx, 0xFFFF", sub {
			new_writer->imul32_reg_reg_imm('eax', 'ecx', 0xFFFFFF80)->imul32_reg_reg_imm('eax', 'ecx', 0x80000000)
				->imul16_reg_reg_imm('ax', 'cx', 0xFF80)->imul16_reg_reg_imm('ax', 'cx', 0xFFFF)->bytes;
		}],
		# the immediate and the displacement may be bound later
		[ "imul rax, rcx, 5\nimul rax, rcx, 1000\nimul rdx, [rbx+8], 1000", sub {
			my ($small, $large, $disp)= (unknown, unknown, unknown);
			my $w= new_writer->imul('rax', 'rcx', $small)->imul('rax', 'rcx', $large)->imul('rdx', ['rbx', $disp], $large);
			$small->value(5); $large->value(1000); $disp->value(8);
			$w->bytes;
		}];
	asm_cases_ok( \@cases, 'imulNN_reg_reg, imulNN_reg_mem, imulNN_reg_reg_imm, imulNN_reg_mem_imm, imul' );

	# forms that don't exist, and immediates that don't fit
	my @bad= (
		[ 'imul64_reg_reg_imm with a 33-bit immediate', sub { new_writer->imul64_reg_reg_imm('rax', 'rcx', 2**32 + 5) } ],
		[ 'imul64_reg_reg_imm with 0xFFFFFFFF',         sub { new_writer->imul64_reg_reg_imm('rax', 'rcx', 0xFFFFFFFF) } ],
		[ 'imul16_reg_mem_imm with a 17-bit immediate', sub { new_writer->imul16_reg_mem_imm('ax', ['rbx'], 0x10005) } ],
		[ "imul('al', 'bl'): no 8-bit two-operand form", sub { new_writer->imul('al', 'bl') } ],
		[ "imul(['rbx'], 'rax'): no memory destination", sub { new_writer->imul(['rbx'], 'rax') } ],
	);
	for (@bad) {
		my ($desc, $code)= @$_;
		ok( !eval { $code->()->bytes; 1 }, "$desc is rejected" );
	}
	done_testing;
};

done_testing;
