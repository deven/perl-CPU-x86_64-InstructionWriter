#! /usr/bin/env perl
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/lib";
use TestASM qw( new_writer asm_ok asm_cases_ok @r64 );
use Test::More;

my $inner= new_writer->cmp('rax', 'rcx')->jne('.done')->add('rax', 'rdx')->label('.done');
my $outer= new_writer->cmp('rax', 0)->jne('.done')->append($inner, '.inner')->push('rax')->label('.done');

my $asm= <<__;
	cmp rax, 0
	jne .done
	cmp rax, rcx
	jne .done2
	add rax, rdx
.done2:
	push rax
.done:
__

asm_ok([$outer->bytes], [$asm], 'nested jump to .done');

asm_cases_ok([
	# The appended writer refers to a label that the outer writer has already anchored.
	# The label must keep its position in the outer writer.
	[ "nop\nnop\nnop\ntop:\nnop\nnop\njmp top", sub {
		my $inner= new_writer->jmp('top');
		new_writer->nop(3)->label('top')->nop(2)->append($inner)->bytes;
	}],
	# The appended writer refers to a label that the outer writer anchors later
	[ "nop\njmp done\nnop\nnop\ndone:\nret", sub {
		my $inner= new_writer->jmp('done');
		new_writer->nop->append($inner)->nop(2)->label('done')->ret->bytes;
	}],
	[ "nop\nlea rsi, [rel msg]\nret\nmsg: db 'X'", sub {
		my $inner= new_writer->lea('rsi', [rip => \'msg']);
		new_writer->nop->append($inner)->ret->label('msg')->data('X')->bytes;
	}],
	# RIP-relative references inside the appended writer must follow the copied labels, so
	# they stay correct when an instruction between the reference and its target changes
	# length during resolution (here: a jump growing to rel32).
	[ "nop\nlea rsi, [rel dat]\njmp skip\ntimes 200 nop\nskip:\nret\ndat: db 'X'", sub {
		my $inner= new_writer
			->lea('rsi', [rip => \'dat'])
			->jmp('skip')->nop(200)->label('skip')->ret
			->label('dat')->data('X');
		new_writer->nop->append($inner)->bytes;
	}],
	# The same writer can be appended more than once, each time with its local labels
	# under a different scope.
	[ "first_top: dec rcx\njnz first_top\nnop\nsecond_top: dec rcx\njnz second_top", sub {
		my $inner= new_writer->label('.top')->dec('rcx')->jnz('.top');
		new_writer->append($inner, '.first')->nop->append($inner, '.second')->bytes;
	}],
	# A label difference inside the appended writer follows the copied labels
	[ "times 3 nop\nmov edx, text_end - text\nret\ntext: db 'Hello'\ntext_end:", sub {
		my $inner= new_writer;
		my ($start, $end)= map $inner->get_label, 1..2;
		$inner->mov('edx', $end - $start)->ret->label($start)->data('Hello')->label($end);
		new_writer->nop(3)->append($inner)->bytes;
	}],
], 'labels shared between outer and appended writer' );

# A label can be anchored in only one of the two writers
ok( !eval { new_writer->label('here')->append(new_writer->nop->label('here')); 1 },
	'a label anchored in both writers is rejected' );

done_testing;
