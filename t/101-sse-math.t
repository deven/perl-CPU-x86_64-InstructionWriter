#! /usr/bin/env perl
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/lib";
use TestASM qw( new_writer iterate_mem_addr_combos asm_ok @r128 @r64 @r32 );
use Test::More;

# Instructions that take an xmm register and then an xmm register or memory operand
subtest xreg_and_xreg_or_mem => sub {
	my (@asm, @out);
	for my $op (qw( addss addsd subss subsd mulss mulsd divss divsd sqrtss sqrtsd
	                ucomiss ucomisd cvtss2sd cvtsd2ss xorps pxor )) {
		my ($xreg_xreg, $xreg_mem)= ("${op}_xreg_xreg", "${op}_xreg_mem");
		for my $r1 (@r128) {
			for my $r2 (@r128) {
				push @asm, "$op $r1, $r2";
				push @out, new_writer->$xreg_xreg($r1, $r2)->bytes;
			}
		}
		for my $reg (@r128[1, -1]) {
			iterate_mem_addr_combos(
				\@asm, sub { "$op $reg, $_[0]" },
				\@out, sub { new_writer->$xreg_mem($reg, [@_])->bytes }
			);
		}
	}
	asm_ok( \@out, \@asm, 'scalar arithmetic, sqrt, ucomis, cvtss2sd, cvtsd2ss, xorps, pxor' );
	done_testing;
};

# Conversions between an xmm register and a general register or integer in memory
subtest convert_integer => sub {
	my (@asm, @out);
	for my $op (qw( cvtsi2ss cvtsi2sd )) {
		my ($xreg_reg, $xreg_mem32, $xreg_mem64)= ("${op}_xreg_reg", "${op}32_xreg_mem", "${op}64_xreg_mem");
		for my $xreg (@r128) {
			for my $reg (@r32, @r64) {
				push @asm, "$op $xreg, $reg";
				push @out, new_writer->$xreg_reg($xreg, $reg)->bytes;
			}
		}
		for my $xreg (@r128[1, -1]) {
			iterate_mem_addr_combos(
				\@asm, sub { "$op $xreg, dword $_[0]" },
				\@out, sub { new_writer->$xreg_mem32($xreg, [@_])->bytes }
			);
			iterate_mem_addr_combos(
				\@asm, sub { "$op $xreg, qword $_[0]" },
				\@out, sub { new_writer->$xreg_mem64($xreg, [@_])->bytes }
			);
		}
	}
	for my $op (qw( cvttss2si cvttsd2si )) {
		my ($reg_xreg, $reg_mem)= ("${op}_reg_xreg", "${op}_reg_mem");
		for my $reg (@r32, @r64) {
			for my $xreg (@r128) {
				push @asm, "$op $reg, $xreg";
				push @out, new_writer->$reg_xreg($reg, $xreg)->bytes;
			}
		}
		for my $reg (@r32[1, -1], @r64[1, -1]) {
			iterate_mem_addr_combos(
				\@asm, sub { "$op $reg, $_[0]" },
				\@out, sub { new_writer->$reg_mem($reg, [@_])->bytes }
			);
		}
	}
	asm_ok( \@out, \@asm, 'cvtsi2ss, cvtsi2sd, cvttss2si, cvttsd2si' );
	done_testing;
};

subtest generic => sub {
	my (@asm, @out);
	push @asm, join "\n",
		'addsd xmm0, xmm1', 'mulss xmm8, [rbx+8]', 'sqrtsd xmm1, xmm1', 'ucomisd xmm0, xmm15',
		'cvtsi2sd xmm0, rax', 'cvtsi2ss xmm0, ecx', 'cvtsi2sd xmm0, qword [rbx]', 'cvtsi2ss xmm9, dword [rbx+8]',
		'cvttsd2si rax, xmm0', 'cvttss2si ecx, [rbx]', 'cvtss2sd xmm0, xmm1', 'cvtsd2ss xmm0, [rbx]',
		'xorps xmm8, xmm8', 'pxor xmm0, xmm0';
	push @out, new_writer
		->addsd('xmm0', 'xmm1')->mulss('xmm8', ['rbx', 8])->sqrtsd('xmm1', 'xmm1')->ucomisd('xmm0', 'xmm15')
		->cvtsi2sd('xmm0', 'rax')->cvtsi2ss('xmm0', 'ecx')->cvtsi2sd('xmm0', ['rbx'], 64)->cvtsi2ss('xmm9', ['rbx', 8], 32)
		->cvttsd2si('rax', 'xmm0')->cvttss2si('ecx', ['rbx'])->cvtss2sd('xmm0', 'xmm1')->cvtsd2ss('xmm0', ['rbx'])
		->xorps('xmm8', 'xmm8')->pxor('xmm0', 'xmm0')->bytes;
	# a constant loaded RIP-relative, followed by a compare and branch
	push @asm, "addsd xmm0, [rel const1]\nucomisd xmm0, [rel const1]\nja above\nret\nabove: ret\nconst1: dq 1.5";
	push @out, new_writer
		->addsd('xmm0', [ rip => \'const1' ])->ucomisd('xmm0', [ rip => \'const1' ])->ja('above')->ret
		->label('above')->ret
		->label('const1')->data_f64(1.5)->bytes;
	asm_ok( \@out, \@asm, 'generic methods, RIP-relative operand' );

	# An integer in memory has no implied width
	for my $op (qw( cvtsi2ss cvtsi2sd )) {
		ok( !eval { new_writer->$op('xmm0', ['rbx'])->bytes; 1 }, "$op from memory without a width is rejected" );
	}
	done_testing;
};

done_testing;
