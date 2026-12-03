#! /usr/bin/env perl
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/lib";
use TestASM qw( new_writer asm_ok asm_cases_ok unknown @r64 @immed32 iterate_mem_addr_combos );
use Test::More;
use File::Temp;
use IPC::Open3 'open3';

my (@asm, @out);
for my $reg (@r64) {
	push @asm, "push $reg\npop $reg";
	push @out, new_writer->push($reg)->pop($reg)->bytes;
}
iterate_mem_addr_combos(
	\@asm, sub { "push qword $_[0]" },
	\@out, sub { new_writer->push([@_], 64)->bytes }
);
for my $immed (@immed32) {
	push @asm, "push qword $immed";
	push @out, new_writer->push($immed, 64)->bytes;
}

asm_ok( \@out, \@asm, 'push / pop' );

# With no register to take the width from, push() of an immediate defaults to the 64-bit
# push, which is what NASM does for a bare "push 5".
asm_cases_ok(
	[ map { my $immed= $_; [ "push $immed", sub { new_writer->push($immed)->bytes } ] } @immed32 ],
	'push(imm) without a bit width is the 64-bit push' );

# An immediate that doesn't fit must croak instead of being silently truncated
for ([ 'push64_imm(2**40)' => sub { new_writer->push64_imm(2**40) } ], [ 'push(2**40, 64)' => sub { new_writer->push(2**40, 64) } ]) {
	my ($desc, $code)= @$_;
	my $bytes= eval { $code->()->bytes };
	ok( !defined $bytes, "$desc croaks" )
		or diag "assembled to: " . join(' ', map sprintf('%02X', ord), split //, $bytes);
}

# The same applies to an immediate that is bound later.  The 32-bit immediate of a push is
# sign-extended, so 0xFFFFFFFF does not fit either.
for my $value (2**40, 0xFFFFFFFF) {
	my $bytes= eval {
		my $imm= unknown;
		my $w= new_writer->push($imm, 64);
		$imm->value($value);
		$w->bytes;
	};
	ok( !defined $bytes, "push of a late-bound $value croaks" );
}
asm_cases_ok([
	[ "push strict dword -1\npush 0x7FFFFFFF", sub {
		my ($small, $large)= (unknown, unknown);
		my $w= new_writer->push($small, 64)->push($large, 64);
		$small->value(-1);
		$large->value(0x7FFFFFFF);
		$w->bytes;
	}],
], 'push of late-bound immediates' );

# The push and pop methods share their names with perl builtins that the module itself
# uses.  They must exist however the module is loaded (INIT blocks don't run for a runtime
# require, string eval, Module::Runtime, plugin loaders...), and defining them must not
# disturb compilation of the module: loading has to be silent.
subtest load_at_compile_time_and_runtime => sub {
	for ([ 'use' => 'use CPU::x86_64::InstructionWriter;' ], [ 'runtime require' => 'require CPU::x86_64::InstructionWriter;' ]) {
		my ($how, $load)= @$_;
		my $code= <<'__';
			BEGIN { open STDERR, '>&', \*STDOUT or die $! }
			use warnings;
			LOAD_THE_MODULE
			for my $method (qw( push pop )) {
				print "$method=", (CPU::x86_64::InstructionWriter->can($method)? 'yes' : 'no'), "\n";
			}
			my $bytes= eval { CPU::x86_64::InstructionWriter->new->push('rax')->pop('rbx')->bytes };
			print "bytes=", (defined $bytes? unpack('H*', $bytes) : "died: $@"), "\n";
__
		$code =~ s/LOAD_THE_MODULE/$load/;
		# Run it from a file through open3, which works without a shell on every platform
		my $script= File::Temp->new(SUFFIX => '.pl');
		print $script $code;
		close $script;
		my $pid= open3(my $child_in, my $child, undef, $^X, (map "-I$_", grep !ref, @INC), "$script");
		close $child_in;
		my $output= do { local $/; <$child> };
		waitpid($pid, 0);
		my ($hex)= $output =~ /^bytes=((?:[0-9a-f]{2})+)$/m;
		my @other= grep !/^(?:push|pop|bytes)=/, split /\n/, $output;

		my $ok= 1;
		$ok &= ok( $output =~ /^push=yes$/m, "push method exists after $how" );
		$ok &= ok( $output =~ /^pop=yes$/m,  "pop method exists after $how" );
		$ok &= ok( !@other, "loading with $how prints no warnings" );
		diag "output of child perl:\n$output" unless $ok;
		asm_ok( [ defined $hex? pack('H*', $hex) : '' ], [ "push rax\npop rbx" ],
			"push / pop assemble correctly after $how" );
	}
	done_testing;
};

done_testing;
