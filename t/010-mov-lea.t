#! /usr/bin/env perl
use strict;
use warnings;
no warnings 'portable';
use FindBin;
use lib "$FindBin::Bin/lib";
use TestASM qw( new_writer iterate_mem_addr_combos asm_ok asm_cases_ok int64 @r64 @r32 @r16 @r8 @r8h @immed64 @immed32 @immed16 @immed8 unknown );
use Test::More;

sub test_mov_reg {
	# Generate every combination of to/from registers
	my (@asm, @out);
	for my $src (@r64) {
		for my $dst (@r64) {
			push @asm, "mov $dst, $src";
			push @out, new_writer->mov64_reg_reg($dst, $src)->bytes;
		}
	}
	asm_ok( \@out, \@asm, '64-bit reg-to-reg instructions' );

	for ([ 32 => \@r32 ], [ 16 => \@r16 ], [ 8 => \@r8 ]) {
		my ($bits, $regs)= @$_;
		my $method= "mov${bits}_reg_reg";
		@asm= (); @out= ();
		for my $src (@$regs) {
			for my $dst (@$regs) {
				push @asm, "mov $dst, $src";
				push @out, new_writer->$method($dst, $src)->bytes;
			}
		}
		asm_ok( \@out, \@asm, "$bits-bit reg-to-reg instructions" );
	}
	done_testing;
}

sub test_mov_const {
	# Test immediate values of every bit length
	my (@asm, @out);
	for my $dst (@r64) {
		for my $val (@immed64) {
			push @asm, "mov $dst, $val";
			push @out, new_writer->mov64_reg_imm($dst, $val)->bytes;
		}
	}
	asm_ok( \@out, \@asm, 'mov64_const' );
	
	@asm= (); @out= ();
	for my $dst (@r32) {
		for my $val (@immed32) {
			push @asm, "mov $dst, $val";
			push @out, new_writer->mov32_reg_imm($dst, $val)->bytes;
		}
	}
	asm_ok( \@out, \@asm, 'mov32_const' );
	
	@asm= (); @out= ();
	for my $dst (@r16) {
		for my $val (@immed16) {
			push @asm, "mov $dst, $val";
			push @out, new_writer->mov16_reg_imm($dst, $val)->bytes;
		}
	}
	asm_ok( \@out, \@asm, 'mov16_const' );
	
	@asm= (); @out= ();
	for my $dst (@r8, @r8h) {
		for my $val (@immed8) {
			push @asm, "mov $dst, $val";
			push @out, new_writer->mov8_reg_imm($dst, $val)->bytes;
		}
	}
	asm_ok( \@out, \@asm, 'mov8_const' );

	done_testing;
}

# An immediate that doesn't fit must croak, like the arithmetic instructions already do,
# instead of being silently truncated.  Only values that are unambiguously too wide are
# used here.
sub test_mov_imm_out_of_range {
	my @too_wide= (
		[ "mov8_reg_imm('al', 300)",            sub { new_writer->mov8_reg_imm('al', 300) } ],
		[ "mov16_reg_imm('ax', 0x10005)",       sub { new_writer->mov16_reg_imm('ax', 0x10005) } ],
		[ "mov32_reg_imm('eax', 2**32+5)",      sub { new_writer->mov32_reg_imm('eax', 2**32 + 5) } ],
		[ "mov('al', 300)",                     sub { new_writer->mov('al', 300) } ],
		[ "mov('eax', 2**32+5)",                sub { new_writer->mov('eax', 2**32 + 5) } ],
		[ "mov8_mem_imm(['rbx'], 300)",         sub { new_writer->mov8_mem_imm(['rbx'], 300) } ],
		[ "mov16_mem_imm(['rbx'], 0x10005)",    sub { new_writer->mov16_mem_imm(['rbx'], 0x10005) } ],
		[ "mov32_mem_imm(['rbx'], 2**32+5)",    sub { new_writer->mov32_mem_imm(['rbx'], 2**32 + 5) } ],
		[ "mov64_mem_imm(['rbx'], 2**40)",      sub { new_writer->mov64_mem_imm(['rbx'], 2**40) } ],
		[ "mov(['rbx'], 2**40, 64)",            sub { new_writer->mov(['rbx'], 2**40, 64) } ],
		# The 32-bit immediate of a 64-bit instruction is sign-extended, so 0xFFFFFFFF
		# would be stored as 0xFFFFFFFFFFFFFFFF.  add64_reg_imm already refuses this
		# value as "wider than 32-bit".
		[ "mov64_mem_imm(['rbx'], 0xFFFFFFFF)", sub { new_writer->mov64_mem_imm(['rbx'], 0xFFFFFFFF) } ],
	);
	for (@too_wide) {
		my ($desc, $code)= @$_;
		local $SIG{__WARN__}= sub {};
		my $bytes= eval { $code->()->bytes };
		ok( !defined $bytes, "$desc croaks" )
			or diag "assembled to: " . join(' ', map sprintf('%02X', ord), split //, $bytes);
	}
	# Controls: the full unsigned and signed ranges stay legal
	my (@asm, @out);
	push @asm, join "\n",
		'mov al, 0xFF', 'mov al, -1', 'mov ax, 0xFFFF', 'mov ax, -1', 'mov eax, 0xFFFFFFFF', 'mov eax, -1',
		'mov byte [rbx], 0xFF', 'mov word [rbx], 0xFFFF', 'mov dword [rbx], 0xFFFFFFFF',
		'mov qword [rbx], 0x7FFFFFFF', 'mov qword [rbx], -1';
	push @out, new_writer
		->mov8_reg_imm('al', 0xFF)->mov8_reg_imm('al', -1)
		->mov16_reg_imm('ax', 0xFFFF)->mov16_reg_imm('ax', -1)
		->mov32_reg_imm('eax', 0xFFFFFFFF)->mov32_reg_imm('eax', -1)
		->mov8_mem_imm(['rbx'], 0xFF)->mov16_mem_imm(['rbx'], 0xFFFF)->mov32_mem_imm(['rbx'], 0xFFFFFFFF)
		->mov64_mem_imm(['rbx'], 0x7FFFFFFF)->mov64_mem_imm(['rbx'], -1)->bytes;
	asm_ok( \@out, \@asm, 'in-range immediates still accepted' );

	# ~$mask and -1 << $n give an unsigned number with the top bit set.  For a 32-bit
	# operand that is the same bits whatever the width of perl's integers.
	@asm= (); @out= ();
	push @asm, "mov eax, -256\nmov dword [rbx], -4096\nmov ecx, -8";
	push @out, new_writer->mov32_reg_imm('eax', ~0xFF)->mov32_mem_imm(['rbx'], ~0xFFF)->mov('ecx', -1 << 3)->bytes;
	# With 64-bit integers it is a 64-bit two's complement number, which stands for the
	# negative number with the same bits, whatever the width of the operand.
	if (~0 > 0xFFFFFFFF) {
		push @asm, "mov al, -1\nmov ax, -256\nmov qword [rbx], -4096\nmov byte [rbx], -8";
		push @out, new_writer->mov8_reg_imm('al', ~0)->mov16_reg_imm('ax', ~0xFF)->mov64_mem_imm(['rbx'], ~0xFFF)
			->mov8_mem_imm(['rbx'], -1 << 3)->bytes;
		ok( !eval { new_writer->mov8_reg_imm('al', ~0xFFF)->bytes; 1 }, "mov8_reg_imm('al', ~0xFFF) croaks" );
		ok( !eval { new_writer->mov32_reg_imm('eax', 2**64)->bytes; 1 }, "mov32_reg_imm('eax', 2**64) croaks" );
	}
	asm_ok( \@out, \@asm, "two's complement immediates" );
}

# Values that are bound after the instruction has been declared
sub test_mov_lazy {
	asm_cases_ok([
		# An instruction may carry more than one lazily-bound value
		(map {
			my ($method, $size)= @$_;
			[ "mov $size [rbx+8], 5", sub {
				my ($disp, $imm)= (unknown, unknown);
				my $w= new_writer->$method(['rbx', $disp], $imm);
				$disp->value(8);
				$imm->value(5);
				$w->bytes;
			}]
		} [ mov64_mem_imm => 'qword' ], [ mov32_mem_imm => 'dword' ], [ mov16_mem_imm => 'word' ], [ mov8_mem_imm => 'byte' ]),
		# start_address may be assigned after instructions have been declared.  Labels
		# created before the assignment must see it.
		[ "nop\nmov rax, 0x1000", sub {
			my $w= new_writer;
			$w->label(my $start)->nop;
			$w->mov('rax', $start);
			$w->start_address(0x1000);
			$w->bytes;
		}],
		# The difference of two labels as an immediate: the length of some data.  It must
		# track the labels as instructions between them are resolved (a jump that grows).
		[ "mov edx, msg_end - msg\nret\nmsg: db 'Hello World', 10\nmsg_end:", sub {
			my $w= new_writer;
			my ($start, $end)= map $w->get_label, 1..2;
			$w->mov('edx', $end - $start)->ret->label($start)->data("Hello World\n")->label($end)->bytes;
		}],
		[ "mov edx, span_end - span\nspan: jmp span_far\ntimes 200 nop\nspan_far:\nspan_end: ret", sub {
			my $w= new_writer;
			my ($start, $end)= map $w->get_label, 1..2;
			$w->mov('edx', $end - $start)->label($start)->jmp('span_far')->nop(200)->label('span_far')->label($end)->ret->bytes;
		}],
	], 'lazy displacement, immediate, start_address, and label difference' );
}

# The shared address sweep avoids index scales that NASM rewrites into a shorter form, such
# as [rcx*2] into [rcx+rcx].  NASM's "nosplit" keyword turns that rewriting off, so that the
# literal encoding of every scale can be checked.
sub test_mov_mem_scale {
	my (@asm, @out);
	for my $base (undef, qw( rax rbp rsp r12 r13 )) {
		for my $index (qw( rax rcx rbp r12 r13 )) {
			for my $scale (1, 2, 4, 8) {
				# One rewrite remains even with nosplit: [r12*1] becomes [r12]
				next if !defined $base && $scale == 1 && $index eq 'r12';
				for my $disp (0, 8, 0x1000) {
					my $addr= join '+', grep defined, $base, "$index*$scale", ($disp? $disp : ());
					push @asm, "mov rdx, [nosplit $addr]\nmov [nosplit $addr], cl";
					push @out, new_writer
						->mov64_reg_mem('rdx', [ $base, $disp, $index, $scale ])
						->mov8_mem_reg([ $base, $disp, $index, $scale ], 'cl')->bytes;
				}
			}
		}
	}
	asm_ok( \@out, \@asm, 'every index scale, with and without a base register' );
	done_testing;
}

sub test_mov_rip_rel {
	my (@asm, @out);
	my $label_n= 1;

	for (['mov64', \@r64], ['mov32', \@r32], ['mov16', \@r16], ['mov8', \@r8]) {
		my ($mov, $regs)= @$_;
		my ($mov_reg_mem, $mov_mem_reg)= ("${mov}_reg_mem", "${mov}_mem_reg");
		my $label= 'some_data_'.$label_n++;
		my $asm= '';
		my $writer= new_writer;
		for (@$regs) {
			$asm .= "mov $_, [ rel $label ]\n";
			$asm .= "mov [ rel $label ], $_\n";
			$writer->$mov_reg_mem($_, [ RIP => \$label ]);
			$writer->$mov_mem_reg([ RIP => \$label ], $_);
		}
		push @asm, $asm . "$label: dq 42\n";
		push @out, $writer->label($label)->data_i64(42)->bytes
	}
	asm_ok( \@out, \@asm, 'movXX_reg_[rel label]' );
}

sub test_mov_mem {
	my (@asm, @out);
	for my $reg (@r64) {
		iterate_mem_addr_combos(
			\@asm, sub { "mov $_[0], $reg" },
			\@out, sub { new_writer->mov64_mem_reg([@_], $reg)->bytes }
		);
		iterate_mem_addr_combos(
			\@asm, sub { "mov $reg, $_[0]" },
			\@out, sub { new_writer->mov64_reg_mem($reg, [@_])->bytes }
		);
	}
	asm_ok( \@out, \@asm, 'mov64_mem_*' );

	@asm= (); @out= ();
	for my $reg (@r32) {
		iterate_mem_addr_combos(
			\@asm, sub { "mov $_[0], $reg" },
			\@out, sub { new_writer->mov32_mem_reg([@_], $reg)->bytes }
		);
		iterate_mem_addr_combos(
			\@asm, sub { "mov $reg, $_[0]" },
			\@out, sub { new_writer->mov32_reg_mem($reg, [@_])->bytes }
		);
	}
	asm_ok( \@out, \@asm, 'mov32_mem_*' );

	@asm= (); @out= ();
	for my $reg (@r16) {
		iterate_mem_addr_combos(
			\@asm, sub { "mov $_[0], $reg" },
			\@out, sub { new_writer->mov16_mem_reg([@_], $reg)->bytes }
		);
		iterate_mem_addr_combos(
			\@asm, sub { "mov $reg, $_[0]" },
			\@out, sub { new_writer->mov16_reg_mem($reg, [@_])->bytes }
		);
	}
	asm_ok( \@out, \@asm, 'mov16_mem_*' );

	@asm= (); @out= ();
	for my $reg (@r8) {
		iterate_mem_addr_combos(
			\@asm, sub { "mov $_[0], $reg" },
			\@out, sub { new_writer->mov8_mem_reg([@_], $reg)->bytes }
		);
		iterate_mem_addr_combos(
			\@asm, sub { "mov $reg, $_[0]" },
			\@out, sub { new_writer->mov8_reg_mem($reg, [@_])->bytes }
		);
	}
	asm_ok( \@out, \@asm, 'mov8_mem_*' );

	done_testing;
}

sub test_mov_ax_addr {
	for ([ mov64 => 'RAX' ], [ mov32 => 'EAX' ], [ mov16 => 'AX' ], [ mov8 => 'AL' ]) {
		my ($mov, $reg)= @$_;
		my ($mov_reg_mem, $mov_mem_reg)= ($mov."_reg_mem", $mov."_mem_reg");
		my (@asm, @out);
		push @asm, "mov $reg, [qword 0xFF00FF00FF00FF00]";
		push @asm, "mov [qword 0xFF00FF00FF00FF00], $reg";
		push @out, new_writer->$mov_reg_mem($reg, [undef, int64('0xFF00FF00FF00FF00')])->bytes;
		push @out, new_writer->$mov_mem_reg([undef, int64('0xFF00FF00FF00FF00')], $reg)->bytes;
		asm_ok( \@out, \@asm, $mov.'_memaddr' );
	}

	for ([ 'RAX', 'mov64_reg_mem' ], [ 'EAX', 'mov32_reg_mem' ], [ 'AX', 'mov16_reg_mem' ], [ 'AL', 'mov8_reg_mem' ]) {
		my ($reg, $mov)= @$_;
		my (@asm, @out, $w, $u);
		push @asm, "mov $reg, [0x7FFFFFFF]";
		$w= new_writer->$mov($reg, [undef, $u= unknown]);
		$u->value(0x7FFFFFFF);
		push @out, $w->bytes;
		push @asm, "mov $reg, [qword 0x1FF00FF00]";
		$w= new_writer->$mov($reg, [undef, $u= unknown]);
		$u->value(0x1FF00FF00);
		push @out, $w->bytes;
		asm_ok( \@out, \@asm, "$mov (lazy)" );
	}
}

sub test_mov_mem_imm {
	my (@asm, @out);
	iterate_mem_addr_combos(
		\@asm, sub { "mov byte $_[0], 42" },
		\@out, sub { new_writer->mov8_mem_imm([@_], 42)->bytes },
	);
	asm_ok( \@out, \@asm, 'mov8_mem_imm' );

	@asm= (); @out= ();
	iterate_mem_addr_combos(
		\@asm, sub { "mov word $_[0], 42" },
		\@out, sub { new_writer->mov16_mem_imm([@_], 42)->bytes },
	);
	asm_ok( \@out, \@asm, 'mov16_mem_imm' );

	@asm= (); @out= ();
	iterate_mem_addr_combos(
		\@asm, sub { "mov dword $_[0], 42" },
		\@out, sub { new_writer->mov32_mem_imm([@_], 42)->bytes },
	);
	asm_ok( \@out, \@asm, 'mov32_mem_imm' );

	@asm= (); @out= ();
	iterate_mem_addr_combos(
		\@asm, sub { "mov qword $_[0], 42" },
		\@out, sub { new_writer->mov64_mem_imm([@_], 42)->bytes },
	);
	asm_ok( \@out, \@asm, 'mov64_mem_imm' );
}

sub test_mov {
	my (@asm, @out);
	push @asm,            "mov EAX, EBX\n    mov ECX, [RDX]\n    mov [RSI], RDI";
	push @out, new_writer->mov('EAX','EBX')->mov('ECX',['RDX'])->mov(['RSI'],'RDI')->bytes;
	push @asm,            "mov EAX, 42\n     mov EAX, [42]\n     mov R12, [R10+11+R12*4]";
	push @out, new_writer->mov('EAX',42)   ->mov('EAX',[undef,42])   ->mov('R12',['R10',11,'R12',4])->bytes;
	asm_ok( \@out, \@asm, 'mov' );
}

sub test_lea {
	my (@asm, @out);
	for my $reg (@r16) {
		iterate_mem_addr_combos(
			\@asm, sub { "lea $reg, $_[0]" },
			\@out, sub { new_writer->lea16_reg_mem($reg, [@_])->bytes }
		);
	}
	asm_ok( \@out, \@asm, 'lea16_reg_mem' );

	@asm= (); @out= ();
	for my $reg (@r32) {
		iterate_mem_addr_combos(
			\@asm, sub { "lea $reg, $_[0]" },
			\@out, sub { new_writer->lea32_reg_mem($reg, [@_])->bytes }
		);
	}
	asm_ok( \@out, \@asm, 'lea32_reg_mem' );

	@asm= (); @out= ();
	for my $reg (@r64) {
		iterate_mem_addr_combos(
			\@asm, sub { "lea $reg, $_[0]" },
			\@out, sub { new_writer->lea64_reg_mem($reg, [@_])->bytes }
		);
	}
	asm_ok( \@out, \@asm, 'lea64_reg_mem' );

	# LEA with a register source (ModRM mod=11) is an invalid instruction; the CPU raises
	# #UD and NASM refuses to assemble it.
	for ([ lea64_reg_reg => 'rax', 'rbx' ], [ lea32_reg_reg => 'eax', 'ebx' ], [ lea16_reg_reg => 'ax', 'bx' ], [ lea => 'rax', 'rbx' ]) {
		my ($method, @regs)= @$_;
		my $bytes= eval { new_writer->$method(@regs)->bytes };
		ok( !defined $bytes, "$method(reg, reg) is rejected" )
			or diag "assembled to invalid instruction: " . join(' ', map sprintf('%02X', ord), split //, $bytes);
	}

	done_testing;
}

sub test_xchg {
	my @widths= ([ 64 => \@r64 ], [ 32 => \@r32 ], [ 16 => \@r16 ], [ 8 => \@r8 ]);
	my (@asm, @out);
	for (@widths) {
		my ($bits, $regs)= @$_;
		my $method= "xchg${bits}_reg_reg";
		for my $r1 (@$regs) {
			for my $r2 (@$regs) {
				push @asm, "xchg $r1, $r2";
				push @out, new_writer->$method($r1, $r2)->bytes;
			}
		}
	}
	# the high-byte registers can pair with each other and with the legacy low bytes
	for my $r1 (qw( al cl ), @r8h) {
		for my $r2 (@r8h) {
			push @asm, "xchg $r1, $r2\nxchg $r2, $r1";
			push @out, new_writer->xchg8_reg_reg($r1, $r2)->xchg8_reg_reg($r2, $r1)->bytes;
		}
	}
	asm_ok( \@out, \@asm, 'xchgNN_reg_reg' );

	@asm= (); @out= ();
	for (@widths) {
		my ($bits, $regs)= @$_;
		my ($reg_mem, $mem_reg)= ("xchg${bits}_reg_mem", "xchg${bits}_mem_reg");
		for my $reg (@$regs[0, 1, -1]) {
			iterate_mem_addr_combos(
				\@asm, sub { "xchg $reg, $_[0]" },
				\@out, sub { new_writer->$reg_mem($reg, [@_])->bytes }
			);
			iterate_mem_addr_combos(
				\@asm, sub { "xchg $_[0], $reg" },
				\@out, sub { new_writer->$mem_reg([@_], $reg)->bytes }
			);
		}
	}
	asm_ok( \@out, \@asm, 'xchgNN_reg_mem, xchgNN_mem_reg' );

	@asm= (); @out= ();
	push @asm, "xchg rax, r12\nxchg ecx, [rbx+8]\nxchg [rbx+8], cx\nxchg ah, cl";
	push @out, new_writer->xchg('rax', 'r12')->xchg('ecx', ['rbx', 8])->xchg(['rbx', 8], 'cx')->xchg('ah', 'cl')->bytes;
	asm_ok( \@out, \@asm, 'xchg' );
	done_testing;
}

sub test_bswap {
	my (@asm, @out);
	for my $reg (@r64) {
		push @asm, "bswap $reg\nbswap $reg";
		push @out, new_writer->bswap64($reg)->bswap($reg)->bytes;
	}
	for my $reg (@r32) {
		push @asm, "bswap $reg\nbswap $reg";
		push @out, new_writer->bswap32($reg)->bswap($reg)->bytes;
	}
	asm_ok( \@out, \@asm, 'bswap64, bswap32, bswap' );
	# there is no 16-bit or 8-bit form
	for my $reg (qw( ax al )) {
		ok( !eval { new_writer->bswap($reg)->bytes; 1 }, "bswap('$reg') is rejected" );
	}
	done_testing;
}

subtest mov_reg => \&test_mov_reg;
subtest mov_const => \&test_mov_const;
subtest mov_imm_out_of_range => \&test_mov_imm_out_of_range;
subtest mov_mem => \&test_mov_mem;
subtest mov_mem_scale => \&test_mov_mem_scale;
subtest mov_rip_rel => \&test_mov_rip_rel;
subtest mov_mem_imm => \&test_mov_mem_imm;
subtest mov_ax_addr => \&test_mov_ax_addr;
subtest mov_lazy => \&test_mov_lazy;
subtest mov => \&test_mov;
subtest lea => \&test_lea;
subtest xchg => \&test_xchg;
subtest bswap => \&test_bswap;
done_testing;
