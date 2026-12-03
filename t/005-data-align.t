#! /usr/bin/env perl
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/lib";
use TestASM qw( new_writer iterate_mem_addr_combos asm_ok asm_cases_ok int64 @r64 @r32 @r16 @r8 @r8h @immed32 @immed16 @immed8 hex_dump );
use Test::More;

subtest data => \&test_data;
sub test_data {
	my $w= new_writer;
	$w->data("\x01\x02\x03");
	is( $w->bytes, "\x01\x02\x03", 'string of bytes' );
	$w->data_i8(4);
	is( $w->bytes, "\x01\x02\x03\x04", 'i8' );
	$w->data_i16(4);
	is( $w->bytes, "\x01\x02\x03\x04\x04\x00", 'i16' );
	$w->data_i32(4);
	is( $w->bytes, "\x01\x02\x03\x04\x04\x00\x04\x00\x00\x00", 'i32' );
	
	$w= new_writer;
	$w->data_i8(ord('A'));
	$w->align2('X');
	is( $w->bytes, "AX", 'align2' );
	$w->align4('X');
	is( $w->bytes, "AXXX", 'align4' );
	$w->align8;
	is( $w->bytes, "AXXX\x90\x90\x90\x90", 'align8' );
	$w->align(16, "\x00");
	is( $w->bytes, "AXXX\x90\x90\x90\x90" . ("\x00" x 8), 'align(16)' );
}

subtest string_tables => \&test_string_tables;
sub test_string_tables {
	my %labels= map +($_ => undef), qw( test testing atest );
	my $w= new_writer->data_str(\%labels);
	is( $w->bytes, "testing\0atest\0", 'combined strings in table' );
	is( $labels{test}->offset, 9, 'test merged with atest' );
	
	%labels= map +($_ => undef), qw( test testing atest );
	$w= new_writer->data_str(\%labels, nul_terminate => 0);
	is( $w->bytes, "testingatest", 'combined strings in table' );
	is( $labels{test}->offset, 0, 'test merged with testing' );

	%labels= map +($_ => undef), qw( test testing atest );
	$w= new_writer->data_str(\%labels, encoding => 'UTF-16LE');
	is( $w->bytes, "t\0e\0s\0t\0i\0n\0g\0\0\0a\0t\0e\0s\0t\0\0\0", 'combined strings in table' )
		or diag hex_dump($w->bytes);
	is( $labels{test}->offset, 18, 'test merged with atest' );
}

# Integer and float data must come out the way NASM writes it: one byte per data_i8 whatever
# the sign, and little-endian floats regardless of the host perl's byte order.
subtest data_vs_nasm => sub {
	asm_cases_ok([
		(map { my $v= $_; [ "db $v", sub { new_writer->data_i8($v)->bytes } ] } -1, -128, 127, 128, 255),
		(map { my $v= $_; [ "dd $v", sub { new_writer->data_f32($v)->bytes } ] } '0.0', '1.5', '-0.375', '1024.0'),
		(map { my $v= $_; [ "dq $v", sub { new_writer->data_f64($v)->bytes } ] } '0.0', '1.5', '-0.375', '1024.0'),
	], 'data_i8, data_f32, data_f64' );
	# The other data directives, alignment with and without a fill byte, and encoded text.
	# A writer aligns relative to its own start, so the alignment case is a NASM section
	# of its own, with NASM told not to pad between sections.
	asm_cases_ok([
		[ "sectalign off\nsection .a1 align=1\ndb 0x41\nalign 2, db 'X'\nalign 4, db 'X'\nalign 8\nalign 16, db 0\nret", sub {
			new_writer->data_i8(0x41)->align2('X')->align4('X')->align8->align(16, "\0")->ret->bytes;
		}],
		[ "section .a2 align=1\ndw 4, -2, 0xFFFF\ndd 4, -2, 0xFFFFFFFF\ndq 4, -2, 0x7FFFFFFFFFFFFFFF\ndb 1, 2, 3", sub {
			new_writer
				->data_i16(4)->data_i16(-2)->data_i16(0xFFFF)
				->data_i32(4)->data_i32(-2)->data_i32(0xFFFFFFFF)
				->data_i64(4)->data_i64(-2)->data_i64(int64('0x7FFFFFFFFFFFFFFF'))
				->data("\x01\x02\x03")->bytes;
		}],
		# "\xE9" is e-acute: two bytes in UTF-8, one 16-bit unit in UTF-16
		[ "section .a3 align=1\ndb 't', 0xC3, 0xA9, 0\ndw 't', 0xE9, 0\ndb 't', 0xC3, 0xA9", sub {
			new_writer->data_str("t\xE9")->data_str("t\xE9", encoding => 'UTF-16LE')
				->data_str("t\xE9", nul_terminate => 0)->bytes;
		}],
	], 'data_i16, data_i32, data_i64, data, align, data_str' );

	# A value that doesn't fit must croak, and never put a wide character into the buffer
	my $bytes= eval { new_writer->data_i8(300)->nop->bytes };
	ok( !defined $bytes, 'data_i8(300) croaks' )
		or diag "assembled to: " . hex_dump($bytes) . (utf8::is_utf8($bytes)? ' (buffer became a character string)' : '');
};

# data_i64 and data_i32 accept a label, and write the label's absolute address once that
# is known.  They also accept the difference of two labels, which needs no start address.
# Each case is assembled by NASM in a section of its own that starts at the same address
# the writer is given, so that several cases fit in one block.
subtest data_labels => sub {
	asm_cases_ok([
		# label already anchored, start address known from the beginning
		[ "section .c1 vstart=0x1000 align=1\nnop\nt1: ret\ndq t1", sub {
			my $w= new_writer(start_address => 0x1000);
			$w->nop->label(my $t1)->ret;
			$w->data_i64($t1)->bytes;
		}],
		# a jump table: switch on RCX
		[ "section .c2 vstart=0x2000 align=1\njmp [table2+rcx*8]\ncase_a: nop\ncase_b: ret\ntable2: dq case_a, case_b", sub {
			my $w= new_writer(start_address => 0x2000);
			$w->jmp_abs_mem([undef, \'table2', 'rcx', 8])
				->label('case_a')->nop
				->label('case_b')->ret
				->label('table2')->data_i64($w->get_label('case_a'))->data_i64($w->get_label('case_b'))
				->bytes;
		}],
		# label anchored after the data, and start address supplied last
		[ "section .c3 vstart=0x3000 align=1\ndq fwd3\nnop\nfwd3: ret", sub {
			my $w= new_writer;
			my $fwd= $w->get_label;
			$w->data_i64($fwd)->nop->label($fwd)->ret;
			$w->start_address->value(0x3000);
			$w->bytes;
		}],
		# 32-bit absolute address
		[ "section .c4 vstart=0x4000 align=1\nnop\nt4: ret\ndd t4", sub {
			my $w= new_writer(start_address => 0x4000);
			$w->nop->label(my $t4)->ret;
			$w->data_i32($t4)->bytes;
		}],
		# a position-independent jump table: offsets of each case from the table, plus a
		# negative difference.  Subtracting labels uses the overloaded minus.
		[ "section .c5 align=1\ntable5: dd case5a - table5, case5b - table5, table5 - case5b\ncase5a: nop\ncase5b: ret", sub {
			my $w= new_writer;
			my ($table, $case_a, $case_b)= map $w->get_label, 1..3;
			$w->label($table)
				->data_i32($case_a - $table)->data_i32($case_b - $table)->data_i32($table - $case_b)
				->label($case_a)->nop
				->label($case_b)->ret
				->bytes;
		}],
		# 64-bit difference
		[ "section .c6 align=1\nstart6: times 300 nop\nend6: dq end6 - start6", sub {
			my $w= new_writer;
			my ($start, $end)= map $w->get_label, 1..2;
			$w->label($start)->nop(300)->label($end)->data_i64($end - $start)->bytes;
		}],
		# the named methods, 8 and 16-bit data, and constants added to a difference
		[ "section .c7 align=1\nstart7: times 5 nop\nend7: dw end7 - start7\ndb end7 - start7\ndd end7 - start7 + 1, end7 - start7 - 1", sub {
			my $w= new_writer;
			my ($start, $end)= map $w->get_label, 1..2;
			my $length= $end->minus($start);
			$w->label($start)->nop(5)->label($end)
				->data_i16($length)->data_i8($length)
				->data_i32($length->plus(1))->data_i32($end - $start - 1)
				->bytes;
		}],
		# a label plus or minus a constant is an absolute address
		[ "section .c8 vstart=0x8000 align=1\nnop\nt8: nop\ndq t8 + 8, t8 - 1\ndd t8 + 0x100", sub {
			my $w= new_writer(start_address => 0x8000);
			$w->nop->label(my $t8)->nop;
			$w->data_i64($t8 + 8)->data_i64($t8->minus(1))->data_i32($t8->plus(0x100))->bytes;
		}],
		# RIP-relative address of a label plus a constant
		[ "section .c9 align=1\nlea rsi, [rel msg9 + 2]\nmov eax, [rel msg9 - 4]\nret\nmsg9: db 'abcdef'", sub {
			my $w= new_writer;
			my $msg= $w->get_label;
			$w->lea('rsi', [ rip => $msg + 2 ])->mov('eax', [ rip => $msg - 4 ])->ret->label($msg)->data('abcdef')->bytes;
		}],
	], 'data_i64 and data_i32 with labels and label differences' );

	# things that make no sense are errors
	my $w= new_writer;
	my ($a, $b, $c)= map $w->get_label, 1..3;
	ok( !eval { my $x= 5 - $a; 1 },          'number minus label is rejected' );
	ok( !eval { my $x= $a + $b; 1 },         'label plus label is rejected' );
	ok( !eval { my $x= ($a - $b) - $c; 1 },  'subtracting a second label is rejected' );
	ok( !eval { new_writer->data_i8($a - $b)->label($b)->nop(300)->label($a)->bytes; 1 },
		'a difference that does not fit the data size is rejected' );
};

# The string-table idiom from the SYNOPSIS and the example scripts:
#   ->lea(REG, [RIP => \$str{$text}]) ... ->data_str(\%str)
subtest rip_relative_string_table => sub {
	asm_cases_ok([
		# The label auto-created for the undef hash element must be stored back into the
		# hash, so that data_str anchors that same label.
		[ qq{lea rsi, [rel msg1]\nret\nmsg1: db "Hello World", 10, 0}, sub {
			my %str;
			my $msg= "Hello World\n";
			new_writer->lea('rsi', [rip => \$str{$msg}])->ret->data_str(\%str)->bytes;
		}],
		# Once the hash element holds a label object (as it does after its first use), a
		# reference to it is a REF rather than a SCALAR.  It must still be accepted.
		[ qq{lea rsi, [rel msg2]\nret\nmsg2: db "Hi", 10, 0}, sub {
			my $msg= "Hi\n";
			my $w= new_writer;
			my %str= ( $msg => $w->get_label );
			$w->lea('rsi', [rip => \$str{$msg}])->ret->data_str(\%str)->bytes;
		}],
		# The natural way to hit both of the above: refer to the same entry twice
		[ qq{lea rsi, [rel msg3]\nlea rdi, [rel msg3]\nret\nmsg3: db "Hi", 10, 0}, sub {
			my %str;
			my $msg= "Hi\n";
			new_writer
				->lea('rsi', [rip => \$str{$msg}])
				->lea('rdi', [rip => \$str{$msg}])
				->ret->data_str(\%str)->bytes;
		}],
	], 'lea of string-table entries' );
};

done_testing;
